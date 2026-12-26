import Foundation

/// The anchor's composition, independent of the scene's entrance and framing.
nonisolated enum LyricMVBeat: Sendable, Equatable {
    case hush, wide, rush, steps, call, page, far, returnHit
}

enum LyricMVScene: Equatable, Sendable {
    case quiet, rush, breath, returnHit
}

struct LyricMVDirection: Equatable, Sendable {
    let scene: LyricMVScene
    /// Reflect the framing, never the glyphs or reading order.
    let mirrored: Bool
    /// Permission for a single line entrance, not for each word.
    let entryMotion: Bool
    var theme: Int = 1
    var beat: LyricMVBeat? = nil

    func themed(_ number: Int, beat: LyricMVBeat?) -> Self {
        guard let beat else {
            var copy = self
            copy.theme = number
            return copy
        }
        let voice: LyricMVScene = switch beat {
        case .hush, .wide, .far, .page: .quiet
        case .rush, .call: .rush
        case .steps: .breath
        case .returnHit: .returnHit
        }
        return Self(scene: voice, mirrored: mirrored, entryMotion: entryMotion, theme: number, beat: beat)
    }
}

/// Compile once for the selected timing. No playhead history or per-frame analysis.
struct LyricMVScore: Sendable {
    private let directions: [Int: LyricMVDirection]
    private let beats: [Int: LyricMVBeat]
    private let starts: [(start: Double, id: Int)]

    /// The light stays on between phrases, but the actual cue still clears.
    /// Derive the last entrance from time, not from the route used to get here.
    private func lineID(at time: Double) -> Int? {
        var lower = 0, upper = starts.count
        while lower < upper {
            let i = (lower + upper) / 2
            if starts[i].start <= time { lower = i + 1 } else { upper = i }
        }
        return lower == 0 ? nil : starts[lower - 1].id
    }

    func direction(at time: Double) -> LyricMVDirection {
        direction(for: lineID(at: time) ?? Int.min)
    }

    func beat(at time: Double) -> LyricMVBeat {
        guard let id = lineID(at: time) else { return .hush }
        return beats[id] ?? .hush
    }

    func direction(for lineID: Int) -> LyricMVDirection {
        directions[lineID] ?? .init(scene: .quiet, mirrored: false, entryMotion: false)
    }

    private struct Phrase {
        let id: Int
        let start: Double
        let end: Double?
        let key: String
        let letters: Int
        let words: Int
        let burst: Double
        let composition: LyricMVBeat

        var duration: Double? { end.map { $0 - start } }

        // A few rapidly timed words can sit inside an otherwise long window.
        // Compare both measures in roughly three-character word units.
        func density(span: Double) -> Double {
            let load = max(Double(letters) / 3, Double(words))
            return max(load / max(0.25, span), burst)
        }
    }

    private struct Frame {
        let scene: LyricMVScene
        let mirrored: Bool
    }

    init(track: TrackLyrics) {
        let phrases = Self.phrases(in: track)
        starts = phrases.map { ($0.start, $0.id) }
        guard !phrases.isEmpty else { directions = [:]; beats = [:]; return }

        // An open LRC tail borrows the typical span for composition only.
        let durations = phrases.compactMap(\.duration).sorted()
        let typicalSpan = durations.isEmpty ? 3 : Self.median(sorted: durations)
        let spans = phrases.map { $0.duration ?? typicalSpan }
        let densities = phrases.indices.map { phrases[$0].density(span: spans[$0]) }
        // Let a sustained fast passage read as a run even when it occupies
        // more than half the record. Anchor the median to its quieter quartile.
        let ranked = densities.sorted()
        let baseline = (Self.median(sorted: ranked) + ranked[ranked.count / 4]) / 2
        let typicalLength = Self.median(sorted: phrases.map { Double($0.letters) }.sorted())
        let rest = min(1, max(0.4, typicalSpan / 4))
        func space(before i: Int) -> Bool {
            guard i > 0, i < phrases.count, let end = phrases[i - 1].end else { return false }
            return phrases[i].start - end >= rest
        }

        var anchor = Anchor()
        var motifs = [String: Frame]()
        var previous: Frame?
        var result = [Int: LyricMVDirection]()
        var lastEntrance: Int?
        for (i, phrase) in phrases.enumerated() {
            let separated = space(before: i)
            let followingRest = space(before: i + 1)
            let pressure = densities[i] / max(0.01, baseline)
            let fast = pressure >= 1.45 || (spans[i] < typicalSpan * 0.75 && pressure >= 1.15)
            anchor.record(phrase, span: spans[i], fast: fast, priorEnd: i == 0 ? nil : phrases[i - 1].end)
            let short = phrase.words <= 2 && (phrase.letters <= 3 ||
                (Double(phrase.letters) <= min(8, typicalLength * 0.6) && pressure < 1.45))
            let clippedRun = spans[i] <= 1 && (
                (i > 0 && !separated && spans[i - 1] <= 1) ||
                (i + 1 < phrases.count && !followingRest && spans[i + 1] <= 1)
            )
            let scene: LyricMVScene
            if short && (separated || followingRest || (!clippedRun && spans[i] <= typicalSpan)) {
                scene = .breath
            } else if clippedRun {
                scene = .rush
            } else if fast {
                scene = .rush
            } else if previous?.scene == .rush && !separated && pressure >= 0.95 && spans[i] <= typicalSpan {
                // Hold the tighter setting through a less crowded row of the same run.
                scene = .rush
            } else {
                scene = .quiet
            }

            let frame: Frame
            if let previous, !separated, phrase.key == phrases[i - 1].key {
                // Adjacent echoes are one gesture, not a series of returns.
                frame = previous
            } else if !clippedRun, let first = motifs[phrase.key] {
                // Long reprises keep their original silhouette. Compact calls can
                // take the field. Both recall the first framing from the other side.
                let hit = phrase.letters <= 14 && spans[i] >= 0.9
                frame = Frame(scene: hit ? .returnHit : first.scene, mirrored: !first.mirrored)
            } else {
                let continuing = !separated && previous?.scene == scene
                frame = Frame(scene: scene, mirrored: continuing && previous?.mirrored == true)
            }
            if !phrase.key.isEmpty, motifs[phrase.key] == nil { motifs[phrase.key] = frame }

            // At most one moving arrival in five media seconds. A nearby return
            // takes precedence over a rush; equal candidates keep the earlier cut.
            var entrance = (frame.scene == .rush || frame.scene == .returnHit) && spans[i] >= 0.9 &&
                (separated || frame.scene != previous?.scene)
            if entrance, let lastEntrance, phrase.start - phrases[lastEntrance].start < 5 {
                let id = phrases[lastEntrance].id
                if frame.scene == .returnHit, let earlier = result[id], earlier.scene == .rush {
                    result[id] = .init(scene: .rush, mirrored: earlier.mirrored, entryMotion: false)
                } else {
                    entrance = false
                }
            }
            if entrance { lastEntrance = i }
            result[phrase.id] = .init(scene: frame.scene, mirrored: frame.mirrored, entryMotion: entrance)
            previous = frame
        }
        directions = result
        beats = anchor.result
    }

    /// Run limits and reprises are resolved at compile time, not from the
    /// last line the listener happened to visit. Do not feed these decisions
    /// back into the scene motifs or the five-second entrance window.
    private struct Anchor {
        var result = [Int: LyricMVBeat]()
        private var first = [String: LyricMVBeat]()
        private var previous: LyricMVBeat?
        private var run = 0

        mutating func record(_ phrase: Phrase, span: Double, fast: Bool, priorEnd: Double?) {
            var beat = phrase.composition
            // Compare absolute timestamps so a decimal boundary survives subtraction.
            let held = phrase.end.map { $0 >= (phrase.start + 0.9).nextDown } ?? (span >= 0.9)
            if let original = first[phrase.key], phrase.letters > 14 {
                beat = original
            } else if first[phrase.key] != nil, held {
                beat = .returnHit
            } else if beat == .wide || beat == .far {
                if fast { beat = .rush }
                else if priorEnd.map({ phrase.start >= ($0 + 0.6).nextDown }) ?? true { beat = .hush }
            }
            if beat == previous, run >= 3, beat != .rush, beat != .steps {
                beat = beat == .far ? .hush : .far
            }
            if !phrase.key.isEmpty, first[phrase.key] == nil { first[phrase.key] = beat }
            result[phrase.id] = beat
            run = beat == previous ? run + 1 : 1
            previous = beat
        }
    }

    /// Saved word ranges already point at the original base, never the
    /// pronunciation. Without alignment, use only explicit word boundaries.
    private static func composition(base: String, units: [String], letters: Int) -> LyricMVBeat {
        func japanese(_ character: Character) -> Bool {
            LyricAnnotation.isKana(character) || character.unicodeScalars.first?.properties.isIdeographic == true
        }
        let singles = units.filter { $0.count == 1 && $0.contains(where: japanese) }
        if singles.count >= 4, Set(singles).count < singles.count { return .steps }
        if units.indices.dropFirst().contains(where: { units[$0 - 1] == units[$0] }) { return .rush }
        if let close = base.last, close == ")" || close == "）",
           let open = base.lastIndex(of: close == ")" ? "(" : "（"),
           base[open...].contains(where: \.isLetter) { return .call }
        let isJapanese = base.contains(where: japanese)
        if letters > (isJapanese ? 13 : 34) { return .page }
        return letters <= (isJapanese ? 4 : 17) ? .wide : .far
    }

    private static func median(sorted: [Double]) -> Double {
        sorted[(sorted.count - 1) / 2] / 2 + sorted[sorted.count / 2] / 2
    }

    private static func phrases(in track: TrackLyrics) -> [Phrase] {
        let alignment = track.savedSync.flatMap { $0.useSyncedTiming ? $0.alignment : nil }
        let events = track.lines.indices.compactMap { index -> (index: Int, start: Double)? in
            guard let start = track.lines[index].time, start.isFinite else { return nil }
            return (index, start)
        }.sorted { $0.start == $1.start ? $0.index < $1.index : $0.start < $1.start }

        var phrases = [Phrase]()
        for (i, event) in events.enumerated() {
            let line = track.lines[event.index]
            let next = i + 1 < events.count ? events[i + 1].start : .infinity
            // Match activeLine: last source row wins ties, even a blank. Blank
            // markers close the previous window but never count as phrases.
            guard event.start < next, !line.text.isEmpty else { continue }
            let timing = alignment?.lines[event.index]
            let end = min(next, timing?.end ?? .infinity)
            let groups = timing?.words.prefix { $0.start < end }
            var burst = 0.0
            if let groups, groups.count >= 3 {
                for j in 2..<groups.count {
                    let span = min(end, groups[j].end) - groups[j - 2].start
                    burst = max(burst, 3 / max(0.25, span))
                }
            }

            // Compare printed bases, independent of reading preferences. Preserve
            // word boundaries so different phrases don't merge into one motif.
            let base = NSMutableString(string: line.text)
            for mark in LyricAnnotation.parse(line.text).reversed() {
                base.replaceCharacters(in: mark.source, with: (line.text as NSString).substring(with: mark.base))
            }
            let printed: String = (base as String).lowercased().filter { !$0.isPunctuation }
            let parts = printed.split(whereSeparator: \.isWhitespace)
            let letters = parts.reduce(0) { $0 + $1.count }
            let source = line.text as NSString
            let units: [String] = groups?.map { word -> String in
                guard word.location >= 0, word.location <= source.length,
                      word.length > 0, word.length <= source.length - word.location else { return "" }
                return source.substring(with: NSRange(location: word.location, length: word.length))
                    .lowercased().filter { !$0.isPunctuation && !$0.isWhitespace }
            }.filter { !$0.isEmpty } ?? parts.map(String.init)
            let beat = composition(base: base as String, units: units, letters: letters)
            phrases.append(Phrase(id: line.id, start: event.start, end: end.isFinite ? end : nil,
                                  key: parts.joined(separator: " "), letters: letters,
                                  words: groups?.count ?? parts.count, burst: burst, composition: beat))
        }
        return phrases
    }
}
