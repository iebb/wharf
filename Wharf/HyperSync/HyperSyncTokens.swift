// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 HyperSync Contributors
// Modified Swift port of HyperAGILab/HyperSync hypersync/text_encoder.py
// at 36edbe210f4b23fec8df24fa8dab26264db87fa6. Adds source-space ranges,
// authored readings, abstention and a native Qwen2 byte-level BPE reader.

import Foundation

/// Plain display lines, not LRC/TTML files. Load once, off the playback thread.
public struct HyperSyncTokens: Sendable {
    public enum Failure: Error, Equatable {
        case invalidModel, sizeLimit
    }

    public struct Word: Sendable, Equatable {
        public let lineIndex: Int           // original line, including blank/skipped lines
        public let utf16: Range<Int>        // highlight; base text only for authored ruby
        public let units: Range<Int>        // into Input.spans; empty for withheld text
        public let readingUTF16: Range<Int>?
        public let markupUTF16: Range<Int>? // entire authored occurrence including delimiters
        /// Eligibility only; matching audio evidence and non-skipped units are still required.
        public var safeToTime: Bool { !units.isEmpty }
    }

    public struct UnsafeSpan: Sendable, Equatable {
        public enum Reason: Sendable, Equatable { case ambiguousParentheses, ambiguousRuby, unsupportedText }
        public let lineIndex: Int
        public let utf16: Range<Int>
        public let reason: Reason
    }

    public struct Input: Sendable {
        public let sourceLines: [String]
        public fileprivate(set) var tokens = [Int32]()
        public fileprivate(set) var jamo = [Int32]()       // [N, 3]
        public fileprivate(set) var bytes = [Int32]()      // [N, 16]
        public fileprivate(set) var byteLens = [Int32]()   // [N]
        public fileprivate(set) var spans = [Range<Int>]() // unit -> tokens
        public fileprivate(set) var unitTexts = [String]()
        public fileprivate(set) var lineUnitSpans = [Range<Int>]()
        public fileprivate(set) var lineMetaPrior = [Float]()
        public fileprivate(set) var sourceLineIndices = [Int]() // model line -> source line
        public fileprivate(set) var words = [Word]()
        public fileprivate(set) var unsafeSpans = [UnsafeSpan]()
    }

    private let bpe: QwenBPE
    private static let lexical = try? NSRegularExpression(pattern: unit)
    private let metadata: NSRegularExpression

    private static let unit = #"[\u4e00-\u9fff\u3400-\u4dbf\uf900-\ufaff]"#
        + #"|[\u3040-\u309f\u30a0-\u30ff][\u3099\u309aーゃゅょャュョぁぃぅぇぉァィゥェォっッ]*"#
        + #"|[\uac00-\ud7af]"#
        + #"|[A-Za-z\u00c0-\u024f\u0400-\u04ff]+(?:['’-][A-Za-z\u00c0-\u024f\u0400-\u04ff]+)*"#
        + #"|[0-9]+(?:\.[0-9]+)?%?"#
    private static let meta = #"(?:作?词|作?曲|词曲|词/曲|曲/词|编曲|制作人?|和声编写?|合声|伴唱|配唱|录音|混音|母带(?:处理)?|监制|出品|发行|企划|统筹|版权|鸣谢|演唱|原唱|歌手|吉他|木吉他|电吉他|贝斯|贝司|鼓|爵士鼓|打击乐|钢琴|键盘|合成器|弦乐|小提琴|大提琴|二胡|笛子|箫|古筝|琵琶|萨克斯|唢呐)\s*[:：/]"#
        + #"|^[\[(【（]\s*(?:verse|chorus|bridge|intro|outro|pre-?chorus|hook|interlude|solo|间奏|前奏|尾奏|副歌|主歌|桥段|男|女|合).*[\])】）]$"#
        + #"|^[\u4e00-\u9fa5A-Za-z0-9_/&\s]{1,12}\s*[:：]$"#
        + #"|^(?:lyrics|music|arranged|produced|composed|written|mixed|mastered)\s+by\b"#
        + #"|^(?:作詞|作曲|編曲|歌|작사|작곡|편곡|OP|SP)\s*[:：]"#

    public init(model: URL) throws {
        guard model.isFileURL, Self.lexical != nil else { throw Failure.invalidModel }
        metadata = try NSRegularExpression(pattern: Self.meta, options: .caseInsensitive)
        bpe = try QwenBPE(model: model)
    }

    /// Model-free eligibility, not evidence of an audio match. Conservatively
    /// reject if we cannot guarantee that the encoded text fits the runtime.
    public nonisolated static func accepts(lines: [String]) -> Bool {
        var remaining = 4_096
        do {
            let units = try segment(lines, unitLimit: 1_024, onWord: { _, _, pieces in
                for piece in pieces {
                    // BPE partitions the normalized UTF-8 bytes. A retained
                    // symbol costs one ID; a pruned one is UTF-8 decoded in
                    // isolation. Even mid-scalar cuts cost at most three IDs
                    // per non-ASCII byte (U+FFFD); ASCII never expands.
                    for byte in QwenBPE.normalized(piece).utf8 {
                        remaining -= byte < 128 ? 1 : 3
                        guard remaining >= 0 else { throw Failure.sizeLimit }
                    }
                }
            })
            return units >= 3
        } catch {
            return false
        }
    }

    /// Empty/unsupported lines have no model row. An all-empty result has no
    /// evidence to align. Never index model output for a word with empty units.
    public func encode(lines: [String]) throws -> Input {
        var result = Input(sourceLines: lines)
        var cache = [String: [Int32]]()
        _ = try Self.segment(lines, unitLimit: 4_096, onWord: { lineIndex, occurrence, pieces in
            let first = result.spans.count
            for piece in pieces {
                let ids: [Int32]
                if let existing = cache[piece] {
                    ids = existing
                } else {
                    ids = try bpe.encode(piece)
                    cache[piece] = ids
                }
                Self.append(piece, ids: ids, to: &result)
            }
            result.words.append(Word(lineIndex: lineIndex, utf16: occurrence.base,
                                     units: first..<result.spans.count, readingUTF16: occurrence.reading,
                                     markupUTF16: occurrence.markup))
        }, endLine: { lineIndex, line, issue in
            if let issue {
                let full = 0..<lines[lineIndex].utf16.count
                result.unsafeSpans.append(UnsafeSpan(lineIndex: lineIndex, utf16: full, reason: issue))
            }
            let start = result.lineUnitSpans.last?.upperBound ?? 0
            if result.spans.count > start {
                result.sourceLineIndices.append(lineIndex)
                result.lineUnitSpans.append(start..<result.spans.count)
                result.lineMetaPrior.append(prior(line, first: result.lineMetaPrior.isEmpty))
            }
        })
        return result
    }

    /// One segmentation path for both callers. Withheld words still produce
    /// source occurrences, but contribute no units to either budget or model.
    private nonisolated static func segment(
        _ lines: [String], unitLimit: Int,
        onWord: (Int, Occurrence, [String]) throws -> Void,
        endLine: (Int, Line, UnsafeSpan.Reason?) -> Void = { _, _, _ in }
    ) throws -> Int {
        try Task.checkCancellation()
        guard lines.count <= 2_048 else { throw Failure.sizeLimit }
        guard let lexical else { throw Failure.invalidModel }
        var remaining = 262_144
        var count = 0
        for (index, raw) in lines.enumerated() {
            try Task.checkCancellation()
            let size = raw.utf8.count
            guard size <= min(8_192, remaining) else { throw Failure.sizeLimit }
            remaining -= size
            let line = Line(raw)
            let source = line.text as NSString
            let (occurrences, issue) = parse(line, source: source, lexical: lexical)
            for occurrence in occurrences {
                var pieces = [String]()
                if issue == nil {
                    for match in occurrence.spoken {
                        let word = source.substring(with: match)
                        let units = Spoken.expand(word, in: line, range: match) ?? Syllables.split(word)
                        guard units.count <= unitLimit - count else { throw Failure.sizeLimit }
                        count += units.count
                        pieces.append(contentsOf: units)
                    }
                }
                try onWord(index, occurrence, pieces)
            }
            endLine(index, line, issue)
        }
        return count
    }

    private static func append(_ piece: String, ids: [Int32], to input: inout Input) {
        let start = input.tokens.count
        input.tokens.append(contentsOf: ids)
        input.spans.append(start..<input.tokens.count)
        input.unitTexts.append(piece)
        if piece.unicodeScalars.count == 1, let scalar = piece.unicodeScalars.first,
           (0xAC00...0xD7A3).contains(scalar.value) {
            let offset = Int32(scalar.value - 0xAC00)
            input.jamo.append(contentsOf: [offset / 588 + 1, (offset % 588) / 28 + 1, offset % 28 + 1])
        } else {
            input.jamo.append(contentsOf: [0, 0, 0])
        }
        // The pronunciation branch uses *un-normalized*, lowercased bytes. Its
        // 16-byte cut can fall inside a multibyte scalar; do not re-decode it.
        let bytes = piece.lowercased().utf8.prefix(16)
        input.byteLens.append(Int32(bytes.count))
        input.bytes.append(contentsOf: bytes.map { Int32($0) })
        input.bytes.append(contentsOf: repeatElement(Int32(0), count: 16 - bytes.count))
    }

    private func prior(_ line: Line, first: Bool) -> Float {
        // A colon in a ruby label isn't a credit. Keep real metadata outside
        // annotations visible to the prior, without changing the source line.
        let visible = NSMutableString(string: line.text)
        for span in line.annotations.reversed() {
            visible.replaceCharacters(in: span.source, with: visible.substring(with: span.base))
        }
        let s = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return 1 }
        if metadata.firstMatch(in: s, range: NSRange(location: 0, length: s.utf16.count)) != nil { return 0.97 }
        if s.contains(" - ") && s.unicodeScalars.count <= 50 { return first ? 0.95 : 0.85 }
        if (s.contains(":") || s.contains("：")) && s.unicodeScalars.count <= 32 { return 0.88 }
        return 0.02
    }

    private struct Occurrence: Sendable {
        let base: Range<Int>
        let reading: Range<Int>?
        let markup: Range<Int>?
        let spoken: [NSRange]
    }

    private nonisolated static func parse(_ line: Line, source: NSString, lexical: NSRegularExpression)
        -> ([Occurrence], UnsafeSpan.Reason?) {
        var words = [Occurrence]()
        var reason: UnsafeSpan.Reason?
        var cursor = 0
        // A sequential aligner cannot disambiguate an annotation from a
        // simultaneous response or choose its extent. Keep the complete line
        // in source space, but withhold it from forced alignment, not just the
        // text inside the parentheses. Never concatenate the two sides.
        func inspectGap(to end: Int) {
            guard cursor < end else { return }
            let gap = source.substring(with: NSRange(location: cursor, length: end - cursor))
            if gap.unicodeScalars.contains(where: { "()（）".unicodeScalars.contains($0) }) {
                reason = .ambiguousParentheses
            } else if reason == nil && gap.unicodeScalars.contains(where: { "《》".unicodeScalars.contains($0) }) {
                reason = .ambiguousRuby
            } else if reason == nil && gap.contains(where: { $0.isLetter || $0.isNumber }) {
                reason = .unsupportedText
            }
        }
        func plainText(to end: Int) {
            guard cursor < end else { return }
            let range = NSRange(location: cursor, length: end - cursor)
            for match in lexical.matches(in: line.text, range: range) {
                let base = match.range
                inspectGap(to: base.location)
                cursor = NSMaxRange(base)
                // Extend a terminal combining mark to the grapheme boundary.
                guard line.ends[base.location] == base.location else {
                    reason = .unsupportedText
                    continue
                }
                let span = base.location..<line.ends[cursor]
                words.append(Occurrence(base: span, reading: nil, markup: nil, spoken: [base]))
            }
            inspectGap(to: end)
        }
        for annotation in line.annotations {
            plainText(to: annotation.source.location)
            cursor = NSMaxRange(annotation.source)
            let base = annotation.base, reading = annotation.reading
            let parts = lexical.matches(in: line.text, range: reading).map(\.range)
            guard annotation.supportsTiming, parts.reduce(0, { $0 + $1.length }) == reading.length else {
                reason = .ambiguousRuby
                continue
            }
            // Only the reading contributes units. Its whole base gets one cue.
            words.append(Occurrence(base: base.location..<NSMaxRange(base), reading: reading.location..<NSMaxRange(reading),
                                    markup: annotation.source.location..<cursor, spoken: parts))
        }
        plainText(to: source.length)
        return (words, reason)
    }
}

private struct Line: Sendable {
    let text: String
    let annotations: [LyricAnnotation]
    let ends: [Int]
    let kana: Bool
    let han: Bool

    nonisolated init(_ source: String) {
        annotations = LyricAnnotation.parse(source)
        // Only the upstream one-to-one full-width translations. Do not trim,
        // fold case, normalize or otherwise shift source UTF-16 coordinates.
        var converted = String.UnicodeScalarView()
        for scalar in source.unicodeScalars {
            switch scalar.value {
            case 0xFF10...0xFF19, 0xFF21...0xFF3A, 0xFF41...0xFF5A, 0xFF05, 0xFF0E:
                converted.append(Unicode.Scalar(scalar.value - 0xFEE0)!)
            default: converted.append(scalar)
            }
        }
        text = String(converted)
        kana = converted.contains { (0x3040...0x30FF).contains($0.value) }
        han = converted.contains { (0x4E00...0x9FFF).contains($0.value) }
        var boundaries = [0]
        for c in source {
            let width = c.utf16.count
            boundaries.append(contentsOf: repeatElement(boundaries.count - 1 + width, count: width))
        }
        ends = boundaries
    }
}

// MARK: - Orthographic segmentation (scalar offsets, not Swift Character offsets)

private enum Syllables: Sendable {
    private static let latin = Set("aeiouyàáâãäåæèéêëìíîïòóôõöøùúûüýÿœāēīōū".unicodeScalars)
    private static let vowels = latin.union("аеёиоуыэюя".unicodeScalars)
    private static let french = Set("èêàâôûîçœùé".unicodeScalars)
    private static let onset2: Set<String> = [
        "ch", "sh", "th", "ph", "wh", "qu", "gh", "tr", "dr", "cr", "pr", "br", "gr", "fr", "kr", "vr",
        "pl", "bl", "cl", "fl", "gl", "sl", "kl", "st", "sp", "sk", "sc", "sm", "sn", "sw", "tw", "wr", "kn", "gn",
        "пр", "бр", "тр", "др", "кр", "гр", "фр", "вл", "бл", "пл", "сл", "ст", "сп", "ск", "св", "зв", "чт", "шт"
    ]
    private static let onset3: Set<String> = ["str", "spr", "scr", "spl", "sch", "thr", "shr", "ств", "стр", "спр", "скр"]
    private static let silentE: Set<String> = ["e", "e's", "e’s", "e'd", "e’d", "e're", "e’re", "e've", "e’ve", "e'll", "e’ll"]
    private static let pronouncedEnt: Set<String> = [
        "parent", "present", "student", "talent", "silent", "current", "agent", "event", "accent", "recent", "decent",
        "client", "patient", "ancient", "different", "innocent", "content", "percent", "prevent", "invent", "intent",
        "extent", "consent", "descent", "comment", "moment", "element", "segment", "payment", "statement", "treatment", "movement"
    ]

    static func split(_ word: String) -> [String] {
        // The caller supplies one UNIT_RE match. Only the alphabetic alternative
        // can be a Latin/Cyrillic compound.
        guard word.unicodeScalars.count >= 4, let first = word.unicodeScalars.first,
              first.value <= 0x024F || (0x0400...0x04FF).contains(first.value) else { return [word] }
        return word.split(separator: "-").flatMap { simple(String($0)) }
    }

    private static func simple(_ piece: String) -> [String] {
        let source = Array(piece.unicodeScalars)
        let n = source.count
        guard n >= 4 else { return [piece] }
        let low = Array(piece.lowercased().unicodeScalars)
        var clusters = [Range<Int>]()
        var i = 0
        while i < n {
            if low[i] == "q", i + 2 < n, low[i + 1] == "u", latin.contains(low[i + 2]) {
                i += 2
            } else if low[i] == "y", i + 1 < n, latin.contains(low[i + 1]),
                      i == 0 || low[i - 1] == "'" || low[i - 1] == "’" || latin.contains(low[i - 1]) {
                i += 1
            } else if vowels.contains(low[i]) {
                let start = i
                i += 1
                while i < n && vowels.contains(low[i]) {
                    if low[i] == "y", i + 1 < n, latin.contains(low[i + 1]) { break }
                    i += 1
                }
                clusters.append(start..<i)
            } else {
                i += 1
            }
        }
        guard clusters.count > 1, let last = clusters.last else { return [piece] }
        if !low.contains(where: { (0x0400...0x04FF).contains($0.value) }), silentTail(low, at: last.lowerBound) {
            clusters.removeLast()
        }
        guard clusters.count > 1 else { return [piece] }
        var start = 0
        var output = [String]()
        for (left, right) in zip(clusters, clusters.dropFirst()) {
            let gap = low[left.upperBound..<right.lowerBound]
            var width = min(1, gap.count)
            if gap.count >= 3 && onset3.contains(text(gap.suffix(3))) { width = 3 }
            else if gap.count >= 2 && onset2.contains(text(gap.suffix(2))) { width = 2 }
            let cut = right.lowerBound - width
            if cut > start && cut < n {
                output.append(text(source[start..<cut]))
                start = cut
            }
        }
        output.append(text(source[start...]))
        return output
    }

    private static func text(_ s: ArraySlice<Unicode.Scalar>) -> String { String(String.UnicodeScalarView(s)) }

    private static func silentTail(_ low: [Unicode.Scalar], at start: Int) -> Bool {
        let tail = text(low[start...])
        let previous = low[start - 1]
        let pair = text(low[max(0, start - 2)..<start])
        let accent = low.contains(where: french.contains)
        let ascii = low.allSatisfy { $0.isASCII }
        if silentE.contains(tail) && !vowels.contains(previous) {
            let syllabicLE = tail == "e" && previous == "l" && start >= 2 && !vowels.contains(low[start - 2])
                && low[start - 2] != "l" && low[start - 2] != "r" && !accent
            return !syllabicLE
        }
        if tail == "ed" {
            return ascii && previous != "t" && previous != "d" && !vowels.contains(previous)
        }
        if tail == "es" {
            return accent || (ascii && !"sxzcg".unicodeScalars.contains(previous) && pair != "sh" && pair != "ch")
        }
        if tail == "ent", start >= 2, !"miu".unicodeScalars.contains(previous), !vowels.contains(previous), pair != "qu",
           accent || (low.count >= 6 && "tsvnlrcgpdbf".unicodeScalars.contains(previous)) {
            return !pronouncedEnt.contains(text(low[...]))
        }
        return false
    }
}

// MARK: - Contextual spoken forms. Expand the occurrence, not its spelling globally.

private enum Spoken: Sendable {
    private static let acronyms: Set<String> = [
        "AI", "UI", "UX", "IO", "IP", "ID", "OS", "OK", "API", "GPU", "CPU", "NPU", "TPU", "ICU", "CEO", "CTO",
        "CFO", "UFO", "USA", "NBA", "VIP", "URL", "APP", "IOS", "EQ", "EDM", "OST", "BGM", "KTV", "MTV", "RTX",
        "GTX", "LLM", "NLP", "TTS", "ASR", "PDF", "USB", "RGB", "LED", "LCD", "RAM", "SSD", "HDD", "SQL", "FPS",
        "BPM", "SNR", "MP3"
    ]
    private static let letters = [
        ["ay"], ["bee"], ["see"], ["dee"], ["ee"], ["ef"], ["gee"], ["aitch"], ["eye"], ["jay"], ["kay"], ["el"],
        ["em"], ["en"], ["oh"], ["pee"], ["cue"], ["are"], ["ess"], ["tea"], ["you"], ["vee"], ["dou", "ble", "you"],
        ["ex"], ["why"], ["zee"]
    ]
    private static let metric = ["m": ["メー", "ト", "ル"], "km": ["キ", "ロ", "メー", "ト", "ル"],
                                 "cm": ["セ", "ン", "チ"], "kg": ["キ", "ロ"]]
    private static let ja = [["ゼ", "ロ"], ["い", "ち"], ["に"], ["さ", "ん"], ["よ", "ん"], ["ご"],
                             ["ろ", "く"], ["な", "な"], ["は", "ち"], ["きゅ", "う"]]
    private static let zh = ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]
    private static let en = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
    private static let teens = [["ten"], ["e", "le", "ven"], ["twelve"], ["thir", "teen"], ["four", "teen"],
                                ["fif", "teen"], ["six", "teen"], ["se", "ven", "teen"], ["eigh", "teen"], ["nine", "teen"]]
    private static let tens = [["twen", "ty"], ["thir", "ty"], ["for", "ty"], ["fif", "ty"], ["six", "ty"],
                               ["se", "ven", "ty"], ["eigh", "ty"], ["nine", "ty"]]

    static func expand(_ word: String, in line: Line, range: NSRange) -> [String]? {
        if (2...5).contains(word.utf8.count) && word.utf8.allSatisfy({ (65...90).contains($0) }) {
            if acronyms.contains(word) || !word.contains(where: { "AEIOUY".contains($0) }) {
                return word.utf8.flatMap { letters[Int($0) - 65] }
            }
            return nil
        }
        if line.kana, let unit = metric[word.lowercased()] {
            let start = String.Index(utf16Offset: range.location, in: line.text)
            let previous = line.text.unicodeScalars[..<start].suffix(2).last { !$0.properties.isWhitespace }
            if let kind = previous?.properties.numericType, kind == .decimal || kind == .digit { return unit }
        }
        guard let first = word.utf8.first, (48...57).contains(first) else { return nil }
        // UNIT_RE guarantees ASCII digits, optional fraction and optional %.
        let percent = word.hasSuffix("%")
        let parts = word.dropLast(percent ? 1 : 0).split(separator: ".")
        let integer = parts[0].utf8.map { Int($0) - 48 }
        let fraction = parts.count == 2 ? parts[1].utf8.map { Int($0) - 48 } : []
        // Never parse an unbounded digit string as an Int. Integer cardinal
        // readings strip leading zeroes, digit-by-digit code readings don't.
        let significant = integer.drop(while: { $0 == 0 })
        let cardinal: Int? = significant.count <= 4 ? significant.reduce(0) { $0 * 10 + $1 } : nil
        if line.kana {
            var result: [String]
            if !fraction.isEmpty && integer.count > 4 { result = integer.flatMap { ja[$0] } }
            else if let cardinal { result = japanese(cardinal) }
            else { result = significant.flatMap { ja[$0] } }
            if !fraction.isEmpty {
                result += ["て", "ん"]
                result += fraction.flatMap { ja[$0] }
            }
            if percent { result += ["パー", "セ", "ン", "ト"] }
            return result
        }
        if line.han {
            var result = percent ? ["百", "分", "之"] : []
            if !fraction.isEmpty {
                if integer.count <= 4, let cardinal { result += chinese(cardinal) }
                else { result += integer.map { zh[$0] } }
                result.append("点")
                result += fraction.map { zh[$0] }
            } else {
                let start = String.Index(utf16Offset: range.location, in: line.text)
                let end = String.Index(utf16Offset: NSMaxRange(range), in: line.text)
                let before = line.text.unicodeScalars[..<start].suffix(10).last { !$0.properties.isWhitespace && $0 != "-" }
                let after = line.text.unicodeScalars[end...].prefix(4).first { !$0.properties.isWhitespace }
                let afterAlpha = before.map { (65...90).contains($0.value) || (97...122).contains($0.value) } ?? false
                let hasUnit = after.map { "元块万亿个次秒分天人首倍米克斤岁度毫千百".unicodeScalars.contains($0) } ?? false
                if !percent && !hasUnit && (afterAlpha || integer[0] == 0 || integer.count >= 4) {
                    result += integer.map { zh[$0] }
                } else if let cardinal { result += chinese(cardinal) }
                else { result += significant.map { zh[$0] } }
            }
            return result
        }
        var result = [String]()
        if integer.count <= 3, let cardinal { result = english(cardinal) }
        else if fraction.isEmpty && integer.count == 4 && !percent {
            result = english(integer[0] * 10 + integer[1])
            let pair = integer[2] * 10 + integer[3]
            if pair == 0 { result += ["hun", "dred"] }
            else if pair < 10 { result += ["oh", en[pair]] }
            else { result += english(pair) }
        } else { result = integer.map { en[$0] } }
        if !fraction.isEmpty {
            result.append("point")
            result += fraction.map { en[$0] }
        }
        if percent { result += ["per", "cent"] }
        return result
    }

    private static func japanese(_ n: Int) -> [String] {
        if n < 10 { return ja[n] }
        let divisor = n < 100 ? 10 : (n < 1_000 ? 100 : 1_000)
        let lead = n / divisor, rest = n % divisor
        var result = lead == 1 ? [] : ja[lead]
        switch divisor {
        case 10: result += ["じゅ", "う"]
        case 100:
            switch lead {
            case 3: result = ["さ", "ん", "びゃ", "く"]
            case 6: result = ["ろっ", "ぴゃ", "く"]
            case 8: result = ["はっ", "ぴゃ", "く"]
            default: result += ["ひゃ", "く"]
            }
        default: result += ["せ", "ん"]
        }
        if rest != 0 { result += japanese(rest) }
        return result
    }

    private static func chinese(_ n: Int) -> [String] {
        if n < 10 { return [zh[n]] }
        if n < 100 {
            var result = n < 20 ? ["十"] : [zh[n / 10], "十"]
            if n % 10 != 0 { result.append(zh[n % 10]) }
            return result
        }
        let divisor = n < 1_000 ? 100 : 1_000
        var result = [zh[n / divisor], divisor == 100 ? "百" : "千"]
        let rest = n % divisor
        if rest != 0 {
            if rest < divisor / 10 { result.append("零") }
            if divisor == 100 && (10..<20).contains(rest) { result.append("一") }
            result += chinese(rest)
        }
        return result
    }

    private static func english(_ n: Int) -> [String] {
        if n < 10 { return [en[n]] }
        if n < 20 { return teens[n - 10] }
        if n < 100 { return tens[n / 10 - 2] + (n % 10 == 0 ? [] : [en[n % 10]]) }
        return [en[n / 100], "hun", "dred"] + (n % 100 == 0 ? [] : english(n % 100))
    }
}

// MARK: - Qwen2. No special tokens or leading space; one independent encode per unit.

private struct QwenBPE: Sendable {
    private typealias Failure = HyperSyncTokens.Failure
    private struct Pruning: Decodable { let keep_old_ids: [Int32] }
    private struct Pair: Hashable, Sendable { let left, right: Int32 }
    private struct Rule: Sendable { let rank: Int; let id: Int32 }
    private struct Symbol { let id: Int32; let end: Int }

    private let split: NSRegularExpression
    private let byteIDs: [Int32]
    private let rules: [Pair: Rule]
    private let remap: [Int32: Int32]
    private let fallback: [Int32]

    init(model: URL) throws {
        try Task.checkCancellation()
        let directory = model.appendingPathComponent("tokenizer", isDirectory: true)
        let decoder = JSONDecoder()
        let keep = try decoder.decode(Pruning.self, from: Self.load(model.appendingPathComponent("vocab_map.json"))).keep_old_ids
        var table = [Int32: Int32](minimumCapacity: keep.count)
        for (new, old) in keep.enumerated() {
            guard old >= 0, table.updateValue(Int32(new), forKey: old) == nil else { throw Failure.invalidModel }
        }
        remap = table
        fallback = try (0..<256).map { i in
            guard let id = table[Int32(i)] else { throw Failure.invalidModel }
            return id
        }
        let vocabulary = try decoder.decode([String: Int32].self, from: Self.load(directory.appendingPathComponent("vocab.json")))
        guard vocabulary.values.allSatisfy({ $0 >= 0 }), Set(vocabulary.values).count == vocabulary.count else {
            throw Failure.invalidModel
        }
        var next = 256
        var alphabet = [Int32]()
        for b in 0..<256 {
            let code: Int
            switch b {
            case 33...126, 161...172, 174...255: code = b
            default: code = next; next += 1
            }
            guard let value = Unicode.Scalar(code), let id = vocabulary[String(value)] else { throw Failure.invalidModel }
            alphabet.append(id)
        }
        byteIDs = alphabet
        try Task.checkCancellation()
        let data = try Self.load(directory.appendingPathComponent("merges.txt"))
        guard let merges = String(data: data, encoding: .utf8) else { throw Failure.invalidModel }
        var byPair = [Pair: Rule](minimumCapacity: vocabulary.count)
        for (rank, row) in merges.split(whereSeparator: \.isNewline).enumerated() {
            if rank == 0 && row.hasPrefix("#version:") { continue }
            if rank.isMultiple(of: 4_096) { try Task.checkCancellation() }
            guard let separator = row.firstIndex(of: " ") else { throw Failure.invalidModel }
            let a = String(row[..<separator]), b = String(row[row.index(after: separator)...])
            guard let left = vocabulary[a], let right = vocabulary[b], let result = vocabulary[a + b] else {
                throw Failure.invalidModel
            }
            byPair[Pair(left: left, right: right)] = Rule(rank: rank, id: result)
        }
        guard !byPair.isEmpty else { throw Failure.invalidModel }
        rules = byPair
        split = try NSRegularExpression(pattern: #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#)
    }

    private static func load(_ url: URL) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard !data.isEmpty, data.count <= 16 * 1_024 * 1_024 else { throw Failure.invalidModel }
        return data
    }

    nonisolated static func normalized(_ unit: String) -> String {
        unit.precomposedStringWithCanonicalMapping
    }

    func encode(_ unit: String) throws -> [Int32] {
        let text = Self.normalized(unit)
        let source = text as NSString
        var ids = [Int32]()
        let full = NSRange(location: 0, length: source.length)
        for match in split.matches(in: text, range: full) {
            let bytes = Array(source.substring(with: match.range).utf8)
            var symbols = bytes.enumerated().map { Symbol(id: byteIDs[Int($0.element)], end: $0.offset + 1) }
            // Merge in vocabulary rank order, leftmost on ties. Keep the actual
            // byte extent of each merged symbol for per-token pruning fallback.
            while symbols.count > 1 {
                var best: Rule?
                var position = 0
                for i in 1..<symbols.count {
                    let pair = Pair(left: symbols[i - 1].id, right: symbols[i].id)
                    if let rule = rules[pair], rule.rank < (best?.rank ?? Int.max) {
                        best = rule
                        position = i
                    }
                }
                guard let best else { break }
                if symbols.count.isMultiple(of: 128) { try Task.checkCancellation() }
                symbols[position - 1] = Symbol(id: best.id, end: symbols[position].end)
                symbols.remove(at: position)
            }
            var start = 0
            for symbol in symbols {
                if let mapped = remap[symbol.id] {
                    ids.append(mapped)
                } else {
                    // Match tokenizer.decode([old_id]).encode('utf-8') even if
                    // the token ends mid-scalar. Upstream indexes old_to_new by
                    // the *numeric byte*, not the Qwen byte-alphabet token ID.
                    let decoded = String(decoding: bytes[start..<symbol.end], as: UTF8.self)
                    for b in decoded.utf8 { ids.append(fallback[Int(b)]) }
                }
                start = symbol.end
            }
        }
        guard !ids.isEmpty else { throw Failure.invalidModel }
        return ids
    }
}
