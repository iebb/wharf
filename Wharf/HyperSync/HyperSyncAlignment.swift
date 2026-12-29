import Foundation

/// Synchronous worker entry. The caller retains and revalidates the recording
/// lease/revision and the verified model directory. Never call on a render thread.
nonisolated enum HyperSyncAlignment: Sendable {
    private typealias Store = SyncedLyricsStore
    private typealias Failure = HyperSyncRuntime.Failure

    static func align(audio: URL, model: URL, original: SyncedLyricsStore.Original,
                      restoredCues: [Double] = []) throws -> SyncedLyricsStore.Alignment {
        try Task.checkCancellation()
        guard !Thread.isMainThread, audio.isFileURL, (audio.host ?? "").isEmpty,
              model.isFileURL, (model.host ?? "").isEmpty else { throw Failure.invalidInput }

        // Even after preflight, refuse the full recording if it exceeds the limit.
        let pcm = try HyperSyncAudio.load(audio)
        let t = try HyperSyncTokens(model: model).encode(lines: original.lines.map(\.text))
        guard t.spans.count >= 3 else { throw Failure.noReliableMatch }
        let input = HyperSyncRuntime.Input(tokens: t.tokens, spanEnd: t.spans.map { Int32($0.upperBound) },
                                           jamo: t.jamo, bytes: t.bytes, byteLens: t.byteLens,
                                           lines: t.lineUnitSpans, priors: t.lineMetaPrior)
        let scores = try HyperSyncRuntime.compute(pcm, input, model: model)
        guard scores.vocalLogit.count == pcm.frameCount10ms else { throw Failure.invalidOutput }
        let path = try HyperSyncDecoder.decode(scores, lineUnitSpans: input.lines, lineMetaPrior: input.priors)
        return try reconstruct(original: original, tokens: t, path: path, scores: scores,
                               duration: pcm.durationSeconds, restoredCues: restoredCues)
    }

    /// Separate from I/O and inference so checks can supply a decoded path. Row
    /// numbers, source line indices and persistent line sequences are distinct.
    static func reconstruct(original: SyncedLyricsStore.Original, tokens t: HyperSyncTokens.Input,
                            path: HyperSyncDecoder.Alignment, scores: HyperSyncDecoder.Scores,
                            duration: Double, restoredCues: [Double] = []) throws -> SyncedLyricsStore.Alignment {
        try Task.checkCancellation()
        let source = original.lines
        guard duration.isFinite, duration > 0, source.count == t.sourceLines.count,
              zip(source, t.sourceLines).allSatisfy({ $0.0.text.utf8.elementsEqual($0.1.utf8) }),
              path.lines.map(\.unitSpan) == t.lineUnitSpans, path.units.count == t.spans.count,
              path.centers80.count == path.units.count else { throw Failure.invalidOutput }
        // supported() indexes the vocal head using the inclusive frame bounds.
        var lastFrame = -1
        for u in path.units where !u.skipped {
            guard lastFrame < u.onFrame, u.onFrame < u.offFrame, u.offFrame < scores.vocalLogit.count,
                  u.confidence.isFinite, u.startSec.isFinite, u.endSec.isFinite else { throw Failure.invalidOutput }
            lastFrame = u.offFrame
        }
        guard HyperSyncRuntime.supported(path, scores: scores) else { throw Failure.noReliableMatch }

        // The decoder is blind. Original cues sanity-check an onset within its
        // fine-search radius (120 frames); they never replace or shift a model
        // boundary. Even withheld lines and timed blanks fence adjacent rows.
        guard duration.isFinite, duration > 0,
              restoredCues.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw Store.Failure.invalidLyrics }
        // An indented LRC tag can be absent from an older record. It has no
        // slot of its own to replace, so it always remains a hard boundary.
        let fixed = restoredCues.sorted()
        var next = duration
        var upper = [Double](repeating: duration, count: source.count)
        for i in source.indices.reversed() {
            upper[i] = next
            if let cue = source[i].time {
                guard cue.isFinite, cue >= 0 else { throw Store.Failure.invalidLyrics }
                next = min(next, cue)
            }
        }
        let path = coalescingFrameEdges(path)
        let rows = Dictionary(uniqueKeysWithValues: zip(t.sourceLineIndices, path.lines.indices))
        let words = Dictionary(grouping: t.words, by: \.lineIndex)
        let unsafe = Set(t.unsafeSpans.map(\.lineIndex))
        var result = [Store.LineTiming?](repeating: nil, count: source.count)
        var previousCue = -Double.infinity
        var previousLine: (index: Int, end: Double)?
        for i in source.indices {
            try Task.checkCancellation()
            let cue = source[i].time
            defer { if let cue { previousCue = max(previousCue, cue) } }
            guard let row = rows[i], !unsafe.contains(i), let occurrences = words[i],
                  t.lineMetaPrior[row] < 0.5, !isLabel(source[i].text),
                  let start = path.lines[row].startSec, let end = path.lines[row].endSec,
                  start >= 0, end <= duration else { continue }
            if let cue {
                guard previousCue < cue, cue < upper[i], abs(start - cue) <= 1.2 else { continue }
                if !fixed.isEmpty {
                    var lo = 0, j = fixed.count
                    while lo < j {
                        let middle = (lo + j) / 2
                        if fixed[middle] < cue { lo = middle + 1 } else { j = middle }
                    }
                    guard (j == 0 || fixed[j - 1] < start),
                          j == fixed.count || (cue < fixed[j] && end <= fixed[j]) else { continue }
                }
            } else if !fixed.isEmpty { continue }
            guard let timing = timing(for: path.lines[row], words: occurrences, path: path, scores: scores) else { continue }
            // Adjacent frames can still overlap after subframe corrections.
            // Neither line owns the disputed interval; don't invent a cut.
            if let prior = previousLine, prior.end > start {
                result[prior.index] = nil
            } else {
                result[i] = timing
            }
            previousLine = (i, end)
        }
        // A confirmed replacement supersedes only its own old timestamp. A
        // rejection restores that boundary and can invalidate another row in
        // either direction. Each pass only removes candidates; no measured
        // onset, end or word is shifted. Stop at the first stable clock.
        var changed: Bool
        repeat {
            try Task.checkCancellation()
            changed = false
            var fence = duration
            for i in source.indices.reversed() {
                if let line = result[i], line.end > fence {
                    result[i] = nil
                    changed = true
                }
                if result[i] == nil, let time = source[i].time { fence = min(fence, time) }
            }
            fence = -.infinity
            for i in source.indices {
                if let line = result[i], line.start <= fence {
                    result[i] = nil
                    changed = true
                }
                if result[i] == nil, let time = source[i].time { fence = max(fence, time) }
            }
        } while changed
        try Task.checkCancellation()
        guard result.contains(where: { $0 != nil }) else { throw Failure.noReliableMatch }
        return .init(duration: duration, lines: result)
    }

    // Two independent offsets can refine the same 10 ms frame edge from
    // opposite sides. A crossing of at most two milliseconds can shorten
    // the earlier highlight to the next measured onset. Never move an onset,
    // merge across skipped/uncertain words, or collapse an instrumental gap.
    static func coalescingFrameEdges(_ path: HyperSyncDecoder.Alignment) -> HyperSyncDecoder.Alignment {
        var units = path.units
        for index in units.indices.dropFirst() {
            let a = units[index - 1], b = units[index]
            let edge = (Double(b.onFrame) - 0.5) * 0.010
            guard !a.skipped, !b.skipped, a.offFrame + 1 == b.onFrame,
                  a.confidence >= 7, b.confidence >= 7,
                  a.startSec < b.startSec, a.endSec > b.startSec,
                  a.endSec - b.startSec <= 0.00200001,
                  abs(b.startSec - edge) <= 0.0051, abs(a.endSec - edge) <= 0.0051 else { continue }
            units[index - 1] = .init(onFrame:a.onFrame, offFrame:a.offFrame, startSec:a.startSec,
                                     endSec:b.startSec, confidence:a.confidence)
        }
        let lines = path.lines.map { line -> HyperSyncDecoder.Line in
            guard let last = line.unitSpan.last, !units[last].skipped, line.endSec == path.units[last].endSec else { return line }
            return .init(unitSpan:line.unitSpan, startSec:line.startSec, endSec:units[last].endSec)
        }
        return .init(centers80:path.centers80, units:units, lines:lines)
    }

    private static func isLabel(_ text: String) -> Bool {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s.hasPrefix("[") && s.hasSuffix("]")) || (s.hasPrefix("【") && s.hasSuffix("】"))
            || (s.hasPrefix("［") && s.hasSuffix("］")) || s.lowercased() == "instrumental" || s == "間奏" || s == "间奏"
    }

    private static func timing(for line: HyperSyncDecoder.Line, words: [HyperSyncTokens.Word],
                               path: HyperSyncDecoder.Alignment, scores: HyperSyncDecoder.Scores) -> Store.LineTiming? {
        var timed = [Store.Word]()
        var cursor = line.unitSpan.lowerBound, strong = 0
        var lastEnd = 0.0
        for word in words {
            guard word.safeToTime, word.units.lowerBound == cursor, word.units.upperBound <= line.unitSpan.upperBound
            else { return nil }
            let first = path.units[cursor]
            var lastFrame: Int?
            for index in word.units {
                let u = path.units[index]
                // Whole-path consensus must not lend confidence to an omitted
                // or weak word. Use the runtime's lower quartile floor on each
                // unit here, and require its median threshold on the line.
                guard !u.skipped, path.centers80[index] >= 0, u.confidence >= 7,
                      u.startSec < u.endSec else { return nil }
                guard u.startSec >= lastEnd else { return nil }
                let vocal = scores.vocalLogit[u.onFrame...u.offFrame]
                guard vocal.filter({ $0 > 0 }).count * 2 >= vocal.count else { return nil }
                // A single display span cannot represent a gap of a whole
                // coarse frame between its syllables. Never stretch over it.
                if let lastFrame, u.onFrame - lastFrame > 8 { return nil }
                if u.confidence >= 10 { strong += 1 }
                lastFrame = u.offFrame
                lastEnd = u.endSec
            }
            // For authored ruby, utf16 covers only the base. Its reading
            // supplied these units once; no markup or spoken text is emitted.
            timed.append(.init(location: word.utf16.lowerBound, length: word.utf16.count,
                               start: first.startSec, end: lastEnd))
            cursor = word.units.upperBound
        }
        guard cursor == line.unitSpan.upperBound, strong * 2 >= line.unitSpan.count,
              let first = timed.first, first.start == line.startSec, lastEnd == line.endSec else { return nil }
        return .init(start: first.start, end: lastEnd, words: timed)
    }
}
