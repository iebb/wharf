import SwiftUI
import UIKit

/// In the tall layout, keep the same slot from opening through the last cue.
/// Only the active words are a button.
struct CoverExcerpt: View {
    @ObservedObject var lyrics: LyricsCoordinator
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title2) private var currentLine: CGFloat = 27
    @ScaledMetric(relativeTo: .body) private var nextLine: CGFloat = 22

    private var excerpt: LyricExcerpt? {
        guard playback.phase == .ready, !playback.hasVideo, !playback.lyricsAtEnd else { return nil }
        let track: TrackLyrics
        if playback.isOfflinePlayback {
            // A cached item can only use words already read from its own asset.
            guard let local = playback.offlineLyrics else { return nil }
            track = local
        } else {
            guard case .loaded(let loaded) = lyrics.state else { return nil }
            track = loaded
        }
        return LyricExcerpt(lyrics: track, elapsed: playback.lyricPosition)
    }

    var body: some View {
        Group {
            if let excerpt, let current = excerpt.current {
                ViewThatFits(in: .vertical) {
                    if let next = excerpt.next {
                        excerptButton(current: current, next: next)
                    }
                    excerptButton(current: current, next: nil)
                }
                .transition(reduceMotion ? .identity : .opacity)
            } else {
                Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .frame(maxWidth: 520)
        .frame(height: ceil(currentLine * 2) + 6 + ceil(nextLine) + 10)
    }

    private func excerptButton(current: String, next: String?) -> some View {
        Button {
            viewer.playerSection = .lyrics
        } label: {
            VStack(spacing: 6) {
                Text(verbatim: current)
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                    // A third measured line makes the pair fail ViewThatFits;
                    // the solo fallback then shows up to two lines, tail-truncated.
                    .lineLimit(next == nil ? 2 : 3)
                if let next {
                    Text(verbatim: next)
                        .font(.body.weight(.medium))
                        .foregroundStyle(coverFutureInk)
                        .lineLimit(1)
                }
            }
            .multilineTextAlignment(.center)
            .truncationMode(.tail)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("nowPlaying.lyrics.excerpt")
        .accessibilityLabel("Show Full Lyrics")
        .accessibilityValue(spokenExcerpt(current: current, next: next))
        .accessibilityHint("Opens lyrics without changing playback.")
    }

    private func spokenExcerpt(current: String, next: String?) -> String {
        let parts: [String?] = [String(localized: "Now: \(current)"), next.map { String(localized: "Next: \($0)") }]
        return parts.compactMap { $0 }
            .map { $0.last?.isPunctuation == true ? $0 : $0 + "." }
            .joined(separator: " ")
    }
}

private let coverFutureInk = Color(WharfColor.dynamicUIColor(
    light: 0x51545E, dark: 0xC2C3CA, increasedLight: 0x36383F, increasedDark: 0xE3E3E8
))
