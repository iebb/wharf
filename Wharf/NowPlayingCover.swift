import SwiftUI
import UIKit

/// Cover has room for the base, not a ruby annotation. Use the reader's
/// pronunciation without changing the source used for Copy or export checks.
struct CoverLyric {
    let words: LyricWordText
    let text: String

    init(_ source: String) {
        words = LyricWordText(source, showsReadings: true)
        guard !words.ruby.isEmpty else { text = source; return }
        let visible = NSMutableString(string: source)
        for span in words.ruby.reversed() {
            visible.replaceCharacters(in: span.source, with: visible.substring(with: span.base))
        }
        text = visible as String
    }

    @MainActor private var phrase: Text {
        let label = words.accessibilityLabel
        return words.spoken.last?.isPunctuation == true ? label : Text("\(label).")
    }

    @MainActor func spokenExcerpt(next: CoverLyric?) -> Text {
        if let next { Text("Now: \(phrase) Next: \(next.phrase)") }
        else { Text("Now: \(phrase)") }
    }
}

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
        // Observe the coordinator as before, but do not publish generated timing
        // outside the reader. Use the cached, original consent-gated document.
        guard let track = playback.timedLyrics else { return nil }
        return LyricExcerpt(lyrics: track, elapsed: playback.lyricPosition)
    }

    var body: some View {
        Group {
            if let excerpt, let active = excerpt.current {
                let current = CoverLyric(active)
                ViewThatFits(in: .vertical) {
                    if let next = excerpt.next {
                        excerptButton(current: current, next: CoverLyric(next))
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

    private func excerptButton(current: CoverLyric, next: CoverLyric?) -> some View {
        Button {
            viewer.playerSection = .lyrics
        } label: {
            VStack(spacing: 6) {
                Text(verbatim: current.text)
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                    // A third measured line makes the pair fail ViewThatFits;
                    // the solo fallback then shows up to two lines, tail-truncated.
                    .lineLimit(next == nil ? 2 : 3)
                if let next {
                    Text(verbatim: next.text)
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
        .accessibilityValue(current.spokenExcerpt(next: next))
        .accessibilityHint("Opens lyrics without changing playback.")
    }
}

private let coverFutureInk = Color(WharfColor.dynamicUIColor(
    light: 0x51545E, dark: 0xC2C3CA, increasedLight: 0x36383F, increasedDark: 0xE3E3E8
))
