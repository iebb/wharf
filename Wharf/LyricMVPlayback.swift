import AVFoundation
import SwiftUI

/// No animation clock of our own. Detect crossings against actual player time,
/// including skips and seeks across multiple words. Most display ticks only
/// compare a pair of numbers; text and the document are not rebuilt per frame.
struct PosterIntervals {
    private let edges: [Double]

    init(_ track: TrackLyrics? = nil) {
        var times = track?.lines.compactMap(\.time) ?? []
        if let saved = track?.savedSync, saved.useSyncedTiming {
            for case let line? in saved.alignment.lines {
                times.append(line.end)
                for word in line.words {
                    times.append(word.start)
                    times.append(word.end)
                }
            }
        }
        edges = times.filter(\.isFinite).sorted()
    }

    func slot(at seconds: Double) -> Int {
        var lower = 0, upper = edges.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if edges[mid] <= seconds { lower = mid + 1 } else { upper = mid }
        }
        return lower
    }
}

@MainActor extension PlaybackController {
    var posterRunning: Bool {
        isPlaying && !isBuffering && !lyricsAtEnd && phase == .ready && posterCanSample
    }

    var posterTime: Double {
        guard posterRunning else { return lyricPosition }
        let sample = player.currentTime()
        return sample.isNumeric && sample.seconds >= 0 ? sample.seconds : lyricPosition
    }
}

struct PosterFrame {
    let cue: LyricMVCue
    let time: Double
}

/// Switching treatments leaves the same ScrollView, manual position, focus,
/// Back to Now action and player mounted. The display link itself is scoped to
/// this presentation; it never schedules a seek or queues an effect.
struct KaraokeWords: View {
    let track: TrackLyrics
    let poster: Bool
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.scenePhase) private var phase
    @State private var intervals = PosterIntervals()
    @State private var marker = 0

    var body: some View {
        let enabled = poster && track.isSynced
        let time = enabled ? sample(at: marker) : playback.lyricPosition
        let cue = KaraokeCue(track, at: time, ended: playback.lyricsAtEnd)
        let frame: PosterFrame? = enabled ? PosterFrame(
            cue: LyricMVCue(track: track, cue: cue, at: time,
                            suggestions: playback.readings.suggestions(itemID: playback.itemID, lyrics: track),
                            itemID: playback.itemID), time: time) : nil
        LoadedLyricsPanel(value: track, sharesPlayerScroll: false, topInset: 0, karaoke: cue, poster: frame)
            .onChange(of: enabled ? track : nil, initial: true) { _, value in
                intervals = PosterIntervals(value)
                marker = intervals.slot(at: playback.posterTime)
            }
            .background {
                if enabled && phase == .active && playback.posterRunning {
                    TimelineView(.animation(minimumInterval: 1.0 / 60)) { _ in
                        let slot = intervals.slot(at: playback.posterTime)
                        Color.clear.onChange(of: slot, initial: true) { _, newSlot in
                            if marker != newSlot { marker = newSlot }
                        }
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }

    private func sample(at _: Int) -> Double { playback.posterTime }
}

/// The active row is the only animated content. Keep a fixed layout through
/// the pulse. A reappearing view always samples the current occurrence rather
/// than starting at its first frame. A seek can go back inside that same hit.
struct LyricPosterLine: View {
    let lyric: LyricWordText
    let frame: PosterFrame
    let stage: CGSize
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = 39
    @State private var settled = false

    private struct Window: Equatable {
        let id: LyricMVCue.Pop.ID?
        let active: Bool
    }

    var body: some View {
        let pop = frame.cue.pop
        let window = Window(id: pop?.id, active: pop.map { $0.elapsed < $0.motionDuration } == true)
        let still = reduced || phase != .active
        let pause = still || !window.active || settled || !playback.posterRunning
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: pause)) { _ in
            let now = playback.posterTime
            let completed = pop.map { now >= $0.start + $0.motionDuration } ?? true
            let factor = pop?.scale(at: now, reduceMotion: still, rate: Double(playback.rate)) ?? 1
            LyricMVText(lyric: lyric, range: pop?.range, wholeLine: pop != nil && pop?.range == nil,
                        scale: factor, fontSize: size, reduceMotion: reduced,
                        groups: frame.cue.groups, stage: stage)
                .onChange(of: completed) { _, done in settled = done }
        }
        .onChange(of: window, initial: true) { _, value in settled = !value.active }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44)
        .transaction { $0.animation = nil }
    }
}
