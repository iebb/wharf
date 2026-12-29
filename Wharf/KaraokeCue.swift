import Foundation

extension TrackLyrics {
    var hasKaraokeLyrics: Bool { lines.contains { !$0.text.isEmpty } }
}

/// This presentation never loads lyrics. Read the same selected timing as the
/// Lyrics pane, including an offline lease's own document. Never fall back to
/// the preceding song while a new item opens.
enum KaraokeContent: Equatable {
    case waiting, ready(TrackLyrics), unavailable

    init(status: NowPlayingStatus, offline: Bool, cached: TrackLyrics?, lyrics: LyricsLoadState) {
        switch status {
        case .inactive: self = .unavailable
        case .opening: self = .waiting
        case .ready, .buffering, .interrupted:
            let state = offline ? (cached.map(LyricsLoadState.loaded) ?? .unavailable) : status.visibleLyrics(lyrics)
            switch state {
            case .loaded(let track) where track.hasKaraokeLyrics: self = .ready(track)
            case .idle, .loading: self = .waiting
            default: self = .unavailable
            }
        }
    }
}

/// The line being followed isn't necessarily active. During an intro or a
/// known rest, reveal the next real cue without selecting it or lighting a word.
struct KaraokeCue {
    let current: LyricLine?
    let next: LyricLine?
    let anchor: LyricLine?
    let highlight: SyncedLyricsStore.Highlight?

    init(_ track: TrackLyrics, at position: Double, ended: Bool) {
        guard track.isSynced, position.isFinite, !ended else {
            current = nil
            next = nil
            anchor = ended && track.isSynced ? track.lines.last(where: { !$0.text.isEmpty }) : nil
            highlight = nil
            return
        }
        let active = track.activeLine(at: position).flatMap { $0.text.isEmpty ? nil : $0 }
        let upcoming = Self.upcoming(in: track, after: position)
        current = active
        next = upcoming
        anchor = active ?? upcoming ?? track.lines.last { !$0.text.isEmpty }
        // Only the selected source and the winning line can light a word.
        // Repeated text, and even duplicate timestamps, are different occurrences.
        if let active, let index = track.lines.firstIndex(where: { $0.id == active.id }),
           let timing = track.timing(at: index), timing.start <= position, position < timing.end,
           let word = timing.words.first(where: { $0.start <= position && position < $0.end }) {
            highlight = .init(sequence: active.id, word: word)
        } else { highlight = nil }
    }

    private static func upcoming(in track: TrackLyrics, after position: Double) -> LyricLine? {
        // Native LRC is ordered. A partial sync can move real timestamps across
        // untouched rows. Resolve ties with the reader's exact last-cue policy;
        // neither source sequence numbers nor repeated text are array offsets.
        let aligned = track.savedSync?.useSyncedTiming == true
        var result: LyricLine?
        for line in track.lines {
            guard !line.text.isEmpty, let time = line.time, time > position, time < (result?.time ?? .infinity),
                  let cue = track.activeLine(at: time), !cue.text.isEmpty else { continue }
            result = cue
            if !aligned { break }
        }
        return result
    }
}
