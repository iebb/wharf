import Foundation

/// Project one Karaoke occurrence, not a queue of hits. Reuse the result while
/// the occurrence is unchanged and sample only the pop at the media position.
struct LyricMVCue: Sendable {
    struct Pop: Identifiable, Sendable {
        struct ID: Hashable, Sendable {
            let itemID: UUID?
            let lineID: Int
            let range: NSRange?
            let start: Double
            let end: Double?
        }

        let id: ID
        let text: LyricWordText
        let elapsed: Double
        private let effectiveEnd: Double

        /// Original UTF-16 word in `current`; nil for a line-only onset.
        var range: NSRange? { id.range }
        var start: Double { id.start }
        var end: Double? { id.end }
        var duration: Double? { end.map { $0 - start } }

        func elapsed(at position: Double) -> Double {
            guard position.isFinite else { return 0 }
            return max(0, min(position, end ?? position) - start)
        }

        fileprivate init(id: ID, text: LyricWordText, at position: Double, nextOnset: Double?) {
            self.id = id
            self.text = text
            elapsed = position - id.start

            // Saved words never overlap, but a withheld LRC row can interrupt
            // one. Limit the accent without rewriting the original interval.
            effectiveEnd = min(id.end ?? .infinity, nextOnset ?? .infinity)
        }

        // Faster playback can only lighten a hit. Compare absolute times and
        // allow one rounding step where decimal timestamps meet a threshold.
        private func fits(_ seconds: Double, at rate: Double) -> Bool {
            effectiveEnd >= (start + seconds * max(1, rate)).nextDown
        }

        private func accent(at rate: Double) -> (entrance: Double, peak: Double, rise: Double, settle: Double)? {
            guard fits(0.180, at: rate) else { return nil }
            if fits(0.320, at: rate) { return (0.84, 1.08, 0.080, 0.190) }
            return (0.97, 1.03, 0.045, 0.120)
        }

        var isDense: Bool { !fits(0.320, at: 1) }
        /// Longest possible active window in media seconds, regardless of rate.
        var motionDuration: Double { accent(at: 1)?.settle ?? 0 }

        func motionProgress(at position: Double) -> Double {
            let window = motionDuration
            guard window > 0 else { return 1 }
            return min(1, elapsed(at: position) / window)
        }

        /// One eased rise and settle in media time, with no spring or replay.
        func scale(at position: Double, reduceMotion: Bool, rate: Double = 1) -> CGFloat {
            guard !reduceMotion, position.isFinite, position >= start, rate.isFinite,
                  let hit = accent(at: rate) else { return 1 }
            let time = position - start
            guard time < hit.settle else { return 1 }
            func ease(_ from: Double, _ to: Double, _ phase: Double) -> CGFloat {
                let remaining = 1 - min(1, max(0, phase))
                return CGFloat(from + (to - from) * (1 - remaining * remaining))
            }
            if time < hit.rise { return ease(hit.entrance, hit.peak, time / hit.rise) }
            return ease(hit.peak, 1, (time - hit.rise) / (hit.settle - hit.rise))
        }
    }

    /// A held or incoming page during a rest. These are the original seek
    /// targets, not a KaraokeCue with a selected line or a word highlight.
    struct QuietPage: Equatable, Sendable {
        let current: LyricLine
        let next: LyricLine?
    }
    let quietPage: QuietPage?
    var isQuiet: Bool { quietPage != nil }

    let current: LyricWordText?
    let next: LyricWordText?
    /// All composable original word ranges, stable even between highlights.
    let groups: [NSRange]
    struct Interval: Equatable {
        let range: NSRange
        let start, end: Double
    }
    private(set) var spans: [Interval] = []
    /// Track order is stable across pauses, repeats, unlit rests and seeks.
    private(set) var lineIndex = 0
    let pop: Pop?

    init(track: TrackLyrics, cue: KaraokeCue, at position: Double,
         suggestions: [Int: [LyricWordText.Ruby]] = [:], itemID: UUID? = nil, showsReadings: Bool = true,
         quietPage: QuietPage? = nil) {
        self.quietPage = quietPage
        guard track.isSynced, position.isFinite else {
            current = nil
            next = nil
            groups = []
            pop = nil
            return
        }
        func annotated(_ line: LyricLine) -> LyricWordText {
            LyricWordText(line.text, showsReadings: showsReadings, suggestions: suggestions[line.id] ?? [])
        }

        // The scroll anchor can survive a rest or EOF. Only an explicit quiet
        // page can substitute for the live lines, without moving the clock.
        next = (quietPage == nil ? cue.next : quietPage?.next).map(annotated)
        guard let line = quietPage?.current ?? cue.current, let start = line.time, start.isFinite,
              quietPage != nil || start <= position else {
            current = nil
            groups = []
            pop = nil
            return
        }
        lineIndex = max(0, line.id)
        let phrase = annotated(line)
        current = phrase
        if let saved = track.savedSync, saved.useSyncedTiming,
           let index = saved.original.lines.firstIndex(where: { $0.sequence == line.id }),
           let timing = saved.alignment.lines[index] {
            // Resolve the whole phrase once for composition. A new suggested
            // reading can make a previously valid subdivision indivisible.
            let valid = timing.words.compactMap { word -> Interval? in
                guard let range = phrase.validatedRange(NSRange(location: word.location, length: word.length)) else { return nil }
                return Interval(range: range, start: word.start, end: word.end)
            }
            spans = valid
            groups = valid.map(\.range)
            guard quietPage == nil, let highlight = cue.highlight, highlight.sequence == line.id else {
                pop = nil
                return
            }
            let word = highlight.word
            let range = NSRange(location: word.location, length: word.length)
            guard start <= word.start, word.start <= position, position < word.end, word.end.isFinite,
                  let slice = phrase.popSlice(for: range) else {
                pop = nil
                return
            }
            let id = Pop.ID(itemID: itemID, lineID: line.id, range: range, start: word.start, end: word.end)
            pop = Pop(id: id, text: slice, at: position, nextOnset: cue.next?.time)
            return
        }

        groups = []
        guard quietPage == nil else { pop = nil; return }
        // The next visible line can skip a blank marker. Partial alignment can
        // also put the next timestamp earlier in source order.
        let end = track.lines.lazy.compactMap(\.time).filter { $0 > start }.min()
        let id = Pop.ID(itemID: itemID, lineID: line.id, range: nil, start: start, end: end)
        pop = Pop(id: id, text: phrase, at: position, nextOnset: cue.next?.time)
    }
}

extension LyricWordText {
    /// A saved word targets the base. Carry the whole notation and rebase any
    /// supplied readings, without searching for another occurrence of its text.
    func popSlice(for range: NSRange) -> LyricWordText? {
        guard let range = validatedRange(range) else { return nil }
        let groups = ruby.filter { NSIntersectionRange(range, $0.source).length > 0 }
        let whole = groups.reduce(range) { NSUnionRange($0, $1.source) }
        if whole.length == source.utf16.count { return self }
        guard let indices = Range(whole, in: source) else { return nil }
        func local(_ part: NSRange) -> NSRange {
            NSRange(location: part.location - whole.location, length: part.length)
        }
        let readings = groups.map { Ruby(source: local($0.source), base: local($0.base), reading: $0.reading) }
        return LyricWordText(String(source[indices]), showsReadings: !groups.isEmpty, suggestions: readings)
    }
}
