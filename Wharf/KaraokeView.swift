import SwiftUI
import UIKit

/// A second presentation of Now Playing, not a new player or lyric session.
struct KaraokeView: View {
    @ObservedObject var lyrics: LyricsCoordinator
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    private var content: KaraokeContent {
        guard !playback.hasVideo, !playback.isPlayingEmail else { return .unavailable }
        return KaraokeContent(status: playback.nowPlayingStatus, offline: playback.isOfflinePlayback,
                              cached: playback.offlineLyrics, lyrics: lyrics.state)
    }

    var body: some View {
        let state = content
        GeometryReader { bounds in
            let compact = bounds.size.height < 480
            let inline = compact && bounds.size.width >= 520
            VStack(spacing: compact ? 2 : 12) {
                header(compact: compact)
                Group {
                    switch state {
                    case .ready(let value):
                        let cue = KaraokeCue(value, at: playback.lyricPosition, ended: playback.lyricsAtEnd)
                        LoadedLyricsPanel(value: value, sharesPlayerScroll: false, karaoke: cue)
                            .id(playback.itemID)
                    case .waiting:
                        if playback.nowPlayingStatus.wait == nil {
                            ProgressView("Finding lyrics…")
                        } else {
                            Color.clear.accessibilityHidden(true)
                        }
                    case .unavailable:
                        Color.clear.accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                let controls = inline ? AnyLayout(HStackLayout(spacing: 24)) : AnyLayout(VStackLayout(spacing: 6))
                controls {
                    PlaybackScrubber()
                    PlaybackTransport(tracksOnly: true)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, compact ? 2 : 12)
            .padding(.horizontal, bounds.size.width < 360 ? 16 : 24)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { NowPlayingPalette.surface(scheme).ignoresSafeArea() }
        .accessibilityAction(.escape) { dismiss() }
        // A skip to a track with no words belongs in Lyrics, which already
        // handles instrumental, unavailable and retry states.
        .onChange(of: state == .unavailable, initial: true) { _, unavailable in
            if unavailable { dismiss() }
        }
    }

    private func header(compact: Bool) -> some View {
        HStack(spacing: 12) {
            MusicSleeve(image: playback.artwork, side: 40, radius: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: playback.title).font(.headline)
                if !compact, let artist = playback.artist, !artist.isEmpty {
                    Text(verbatim: artist).font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: [playback.title, playback.artist].compactMap { $0 }.joined(separator: ", ")))
            .accessibilityValue(Text(verbatim: playback.nowPlayingStatus.wait ?? playback.playerStateLabel ?? ""))
            .accessibilityAddTraits(.isHeader)
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(Color(.tertiarySystemFill), in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Karaoke")
            .accessibilityHint("Returns to Lyrics without pausing.")
            .accessibilityIdentifier("nowPlaying.karaoke.close")
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Use exactly the same TextKit layout for every position of the underline,
/// including inter-word rests. A word change must never rewrap the line.
struct KaraokeLine: View {
    let lyric: LyricWordText
    let range: NSRange?
    let ink: Color
    let current: Bool
    let next: Bool
    let timed: Bool
    let time: Double?
    let seek: (Double) -> Void
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @ScaledMetric(relativeTo: .title2) private var headline: CGFloat = 36
    @ScaledMetric(relativeTo: .title2) private var other: CGFloat = 25

    private var pointSize: CGFloat {
        let scale: CGFloat = verticalSize == .compact ? 0.85 : horizontalSize == .regular ? 1.25 : 1
        if current { return headline * scale }
        if !timed { return headline * 0.84 * scale }
        return other * (next ? 1.15 : 1) * scale
    }

    var body: some View {
        if let time {
            Button { seek(time) } label: { text.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityHint("Seeks to \(PlaybackSpeech.duration(time)).")
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = lyric.source }
                }
        } else {
            text.accessibilityElement(children: .ignore).accessibilityLabel(label)
        }
    }

    private var text: some View {
        LyricRubyText(line: lyric, range: range, ink: timed ? ink : .primary,
                      weight: current ? .bold : next ? .semibold : .medium,
                      selectable: time == nil, scaledFontSize: pointSize)
            .allowsHitTesting(time == nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    private var label: Text {
        if current { return Text("Now: \(lyric.accessibilityLabel)") }
        if next { return Text("Next line: \(lyric.accessibilityLabel)") }
        return lyric.accessibilityLabel
    }
}
