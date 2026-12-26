import Foundation
import NaturalLanguage

/// Display-only. Neither model offsets nor these suggestions are timing data.
nonisolated enum JapaneseReadingSuggestions {
    /// One raw alternative per row, without gloss overrides or cross-occurrence
    /// forcing. `base` is UTF-16 in the supplied control line. If it includes
    /// trailing okurigana, `reading` must include that same suffix.
    struct Prediction: Sendable {
        let base: NSRange
        let reading: String
        let confidence: Double
    }
    typealias Predictor = @Sendable (String) async -> [Prediction]

    private typealias Ruby = LyricWordText.Ruby
    private struct Alternative {
        let kana: String?
        let confidence: Double
    }
    private struct Pair: Hashable {
        let word: String
        let kana: String
    }
    private struct Candidate {
        let ruby: Ruby
        let pair: Pair
        let controlBase: NSRange
        let boundary: Bool
    }

    private enum Selection { case supplied, inferred, both }

    /// Both kinds of suggestion in source order, using one pass per eligible line.
    @concurrent static func suggestions(_ lines: [String], timedWords: [[NSRange]] = [],
                                        predict: Predictor? = nil) async -> [[LyricWordText.Ruby]] {
        await evaluate(lines, timedWords: timedWords, predict: predict, selection: .both)
    }

    @concurrent static func annotations(_ lines: [String], timedWords: [[NSRange]] = [],
                                        predict: Predictor? = nil) async -> [[LyricWordText.Ruby]] {
        await evaluate(lines, timedWords: timedWords, predict: predict, selection: .supplied)
    }

    @concurrent static func analyze(_ lines: [String], predict: Predictor? = nil) async -> [[LyricWordText.Ruby]] {
        await evaluate(lines, timedWords: [], predict: predict, selection: .inferred)
    }

    private static func evaluate(_ lines: [String], timedWords: [[NSRange]], predict: Predictor?,
                                 selection: Selection) async -> [[Ruby]] {
        let empty = [[Ruby]](repeating: [], count: lines.count)
        guard let predict, canProcess(lines), timedWords.isEmpty || timedWords.count == lines.count else { return empty }
        var authored = Set<Pair>()
        var occurrences = [Pair: Set<String>]()
        var proposals = [(line: Int, candidate: Candidate, confidence: Double)]()
        var groups = [Int](repeating: 0, count: lines.count)
        var result = empty

        for (i, source) in lines.enumerated() {
            guard !Task.isCancelled else { return empty }
            guard source.utf8.count <= 1_024 else { continue }
            if selection == .supplied, !source.contains(where: { "（(｜".contains($0) }) { continue }
            let marks = LyricAnnotation.parse(source)
            for mark in marks {
                let raw = source as NSString
                if let kana = hiragana(raw.substring(with: mark.reading)) {
                    authored.insert(Pair(word: raw.substring(with: mark.base), kana: kana))
                }
            }
            let timing = timedWords.isEmpty ? [] : timedWords[i]
            guard timing.count <= 256, timing.allSatisfy({ valid($0, in: source) }),
                  let line = extract(source, excluding: marks, timing: timing),
                  !line.candidates.isEmpty || (selection != .supplied && line.groups == 0) else { continue }
            groups[i] = line.groups
            let ranks = ranking(await predict(line.control), in: line.control)
            guard !Task.isCancelled else { return empty }
            for candidate in line.candidates {
                let base = candidate.controlBase, kana = candidate.pair.kana
                guard let values = ranks[base], let best = values.first,
                      (line.control as NSString).substring(with: base) == candidate.pair.word,
                      !(kana.count.isMultiple(of: 2) && kana.prefix(kana.count / 2) == kana.suffix(kana.count / 2)),
                      let match = values.prefix(3).first(where: { $0.kana == kana }),
                      match.confidence >= 0.25, best.confidence - match.confidence <= 0.50 else { continue }
                occurrences[candidate.pair, default: []].insert(line.control)
                proposals.append((i, candidate, match.confidence))
            }
            guard selection != .supplied else { continue }
            for (base, values) in ranks {
                guard let best = values.first, let kana = best.kana, best.confidence >= 0.75,
                      best.confidence - (values.dropFirst().first?.confidence ?? 0) >= 0.50,
                      let original = line.unmarked(base, in: source), fitsTiming(original, timing) else { continue }
                result[i].append(Ruby(source: original, base: original, reading: kana))
            }
        }

        var supplied = empty
        for (index, candidate, confidence) in proposals {
            // Weak evidence beside another word needs independent corroboration.
            // No amount of repetition substitutes for support at this occurrence.
            let pair = candidate.pair
            if candidate.boundary || confidence >= 0.75 || authored.contains(pair) || (occurrences[pair]?.count ?? 0) > 1 {
                supplied[index].append(candidate.ruby)
            }
        }
        for i in lines.indices {
            // Unresolved parentheses could be separate vocals. Keep other
            // confirmed glosses, but don't infer new readings from that line.
            if supplied[i].count != groups[i] { result[i] = [] }
            if selection != .inferred { result[i] += supplied[i] }
            result[i].sort { $0.source.location < $1.source.location }
        }
        return Task.isCancelled ? empty : result
    }

    /// Allow either a stem or the full inflected token from the reader. Strip
    /// only a literal matching kana suffix, never a guessed syllable count.
    private static func ranking(_ values: [Prediction], in text: String) -> [NSRange: [Alternative]] {
        guard !Task.isCancelled, (1...256).contains(values.count) else { return [:] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        tokenizer.string = text
        let tokens = tokenizer.tokens(for: text.startIndex..<text.endIndex)
        var result = [NSRange: [Alternative]]()
        var end = 0
        for (span, rows) in Dictionary(grouping: values, by: \.base).sorted(by: { $0.key.location < $1.key.location }) {
            guard valid(span, in: text), let indices = Range(span, in: text),
                  rows.allSatisfy({ $0.confidence.isFinite && (0...1).contains($0.confidence) }) else { continue }
            let stem = text[indices].prefix(while: isKanji)
            guard (1...6).contains(stem.count), covers(stem, in: text, tokens: tokens) else { continue }
            let trailing = String(text[stem.endIndex..<indices.upperBound])
            guard let suffix = trailing.isEmpty ? "" : hiragana(trailing) else { continue }
            let base = NSRange(stem.startIndex..<stem.endIndex, in: text)
            guard base.location >= end else { return [:] }
            end = NSMaxRange(base)
            // Keep the mass of unknown/cross-boundary alternatives in the
            // margin. Dropping them could promote an unsupported runner-up.
            let alternatives = rows.sorted { $0.confidence > $1.confidence }.map { row in
                let kana = hiragana(row.reading).flatMap { full -> String? in
                    guard suffix.isEmpty || full.hasSuffix(suffix) else { return nil }
                    let reading = String(full.dropLast(suffix.count))
                    guard (1...min(16, 4 * stem.count)).contains(reading.count) else { return nil }
                    return reading
                }
                return Alternative(kana: kana, confidence: row.confidence)
            }
            if alternatives.first?.kana != nil { result[base] = alternatives }
        }
        return result
    }

    /// A compound may span adjacent Japanese tokens but cannot cross a gap or
    /// cut a word except to leave its trailing kana in place.
    private static func covers(_ stem: Substring, in text: String, tokens: [Range<String.Index>]) -> Bool {
        var next = stem.startIndex
        for token in tokens where token.lowerBound == next {
            next = token.upperBound
            if next >= stem.endIndex { return text[stem.endIndex..<next].allSatisfy(LyricAnnotation.isKana) }
        }
        return false
    }

    private static func canProcess(_ lines: [String]) -> Bool {
        guard lines.count <= 2_048 else { return false }
        var bytes = 262_144
        for line in lines {
            guard !Task.isCancelled, line.utf8.count <= bytes else { return false }
            bytes -= line.utf8.count
        }
        return true
    }

    private static func valid(_ range: NSRange, in text: String) -> Bool {
        guard range.location >= 0, range.length > 0, range.location <= text.utf16.count - range.length,
              let indices = Range(range, in: text), text.indices.contains(indices.lowerBound),
              indices.upperBound == text.endIndex || text.indices.contains(indices.upperBound) else { return false }
        return NSRange(indices, in: text) == range
    }

    private static func fitsTiming(_ base: NSRange, _ timing: [NSRange]) -> Bool {
        timing.allSatisfy { range in
            let overlap = NSIntersectionRange(range, base).length
            return overlap == 0 || overlap == base.length
        }
    }

    /// Protect authored notation without changing any original UTF-16 offsets.
    private static func visible(_ source: String, excluding marks: [LyricAnnotation]) -> String? {
        let masked = NSMutableString(string: source)
        for mark in marks {
            masked.replaceCharacters(in: mark.source, with: String(repeating: " ", count: mark.source.length))
        }
        let text = masked as String
        guard !text.contains(where: { "｜|《》<>[]［］＜＞:：".contains($0) || $0.isNewline }),
              !text.contains("ルビ"), text.contains(where: isKanji) else { return nil }
        // Isolated glosses can leave just the ideographs for prediction. Judge
        // language before removal; don't require extra kana or punctuation.
        let ordinary = text.contains(where: LyricAnnotation.isKana)
        let annotated = marks.contains(where: \.supportsTiming) || (ordinary && text.contains(where: { "(（".contains($0) }))
        if annotated && text.allSatisfy({ !$0.isLetter || isKanji($0) || LyricAnnotation.isKana($0) }) { return text }
        guard ordinary, NLLanguageRecognizer.dominantLanguage(for: text) == .japanese else { return nil }
        return text
    }

    private static func isKanji(_ character: Character) -> Bool {
        character.isLetter && character.unicodeScalars.count == 1 &&
            character.unicodeScalars.first?.properties.isIdeographic == true
    }

    private static func hiragana(_ raw: String) -> String? {
        guard (1...64).contains(raw.utf8.count), raw.allSatisfy(LyricAnnotation.isKana),
              let kana = raw.precomposedStringWithCompatibilityMapping.applyingTransform(.hiraganaToKatakana, reverse: true),
              kana.unicodeScalars.allSatisfy({ (0x3041...0x3096).contains($0.value) }) else { return nil }
        return kana
    }

    private struct Line {
        var control = ""
        var plain = [(control: NSRange, original: Int)]()
        var candidates = [Candidate]()
        let groups: Int

        /// Only an unbroken, unmarked slice can accept a new reading. Never
        /// search for the model's text: adjacent occurrences can be identical.
        func unmarked(_ range: NSRange, in source: String) -> NSRange? {
            guard let slice = plain.first(where: { NSIntersectionRange($0.control, range) == range }) else { return nil }
            let offset = slice.original + range.location - slice.control.location
            let original = NSRange(location: offset, length: range.length)
            guard JapaneseReadingSuggestions.valid(original, in: source),
                  (source as NSString).substring(with: original).utf16.elementsEqual(
                    (control as NSString).substring(with: range).utf16) else { return nil }
            return original
        }
    }

    /// Include the bases for context but never reveal written pronunciations to
    /// the reader. Only unchanged text between these spans is eligible to fill.
    private static func extract(_ source: String, excluding marks: [LyricAnnotation], timing: [NSRange]) -> Line? {
        guard let text = visible(source, excluding: marks) else { return nil }
        let groups = text.matches(of: #/\([^()（）]*\)|（[^()（）]*）/#)
        guard groups.count <= 24, groups.count * 2 == text.filter({ "(（)）".contains($0) }).count else { return nil }
        var spans = marks.map { (whole: $0.source, base: $0.base, supplied: String?.none) }
        for group in groups {
            let open = group.range.lowerBound, end = group.range.upperBound
            var start = open
            while start > text.startIndex, isKanji(text[text.index(before: start)]) { start = text.index(before: start) }
            let whole = NSRange(start..<end, in: text)
            let base = NSRange(start..<open, in: text)
            let suffix = NSRange(group.range, in: text)
            let supplied = String(text[group.range].dropFirst().dropLast())
            // A separately timed echo is still a vocal, even if the words match.
            let eligible = start != open && fitsTiming(base, timing) &&
                !timing.contains(where: { NSIntersectionRange($0, suffix).length > 0 }) &&
                !text[..<start].hasSuffix(supplied) && !text[end...].hasPrefix(supplied)
            spans.append((whole, base, eligible ? supplied : nil))
        }

        var line = Line(groups: groups.count)
        let raw = source as NSString
        var cursor = 0
        func appendPlain(until end: Int) {
            guard end > cursor else { return }
            let plain = NSRange(location: line.control.utf16.count, length: end - cursor)
            line.plain.append((plain, cursor))
            line.control += raw.substring(with: NSRange(location: cursor, length: end - cursor))
        }
        for span in spans.sorted(by: { $0.whole.location < $1.whole.location }) {
            guard cursor <= span.whole.location, valid(span.whole, in: source) else { return nil }
            appendPlain(until: span.whole.location)
            let controlBase = NSRange(location: line.control.utf16.count, length: span.base.length)
            let word = raw.substring(with: span.base)
            line.control += word
            cursor = NSMaxRange(span.whole)
            guard let supplied = span.supplied, let kana = hiragana(supplied),
                  (1...6).contains(word.count), (2...min(16, 4 * word.count)).contains(kana.count),
                  let indices = Range(span.whole, in: source) else { continue }
            let end = indices.upperBound
            let boundary = end == source.endIndex || !source[end].isLetter || LyricAnnotation.isKana(source[end])
            let ruby = Ruby(source: span.whole, base: span.base, reading: supplied)
            line.candidates.append(Candidate(ruby: ruby, pair: Pair(word: word, kana: kana),
                                             controlBase: controlBase, boundary: boundary))
        }
        appendPlain(until: raw.length)
        return line
    }
}
