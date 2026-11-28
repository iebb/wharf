import SwiftUI

/// Adapted from Telisten 78b7506 LyricsPanel (Copyright (c) 2026 Kitta
/// Ltd, BSD-3-Clause; full license in LyricsService.swift).
/// Embedded in Wharf's existing Now Playing, preserving its transport.
struct LyricsPanel: View {
    @ObservedObject var lyrics: LyricsCoordinator
    /// At tight sizes the player scrolls as one document, without an inner viewport.
    var sharesPlayerScroll = false
    @EnvironmentObject private var playback: PlaybackController
    @ObservedObject private var preferences = LyricsPreferences.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var following = true
    @State private var userScrolling = false

    private enum Anchor: Hashable { case start, line(Int) }

    var body: some View {
        Group {
            switch lyrics.state {
            case .loaded(let value):
                if sharesPlayerScroll {
                    lyricRows(value, active: value.activeLine(at: playback.elapsed))
                } else {
                    lyricsViewport(value)
                }
            default:
                if sharesPlayerScroll {
                    statusContent
                } else {
                    ScrollView { statusContent }
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .onChange(of: lyrics.state) { _, _ in
            following = true
            userScrolling = false
        }
    }

    private var statusContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch lyrics.state {
            case .idle:
                if playback.phase == .loading {
                    Text("Lyrics will appear when the song is ready.")
                        .foregroundStyle(NowPlayingTextStyle.detail(colorScheme))
                } else {
                    ProgressView("Finding lyrics…")
                }
            case .loading:
                ProgressView("Finding lyrics…")
            case .instrumental:
                status("Instrumental", symbol: "music.note", detail: "This recording has no lyrics.")
            case .unavailable:
                status("No lyrics found", symbol: "quote.bubble", detail: preferences.lookUpOnline
                       ? nil : "Wharf didn’t find lyrics in the song file or a matching lyrics file.")
            case .failed:
                status("Lyrics unavailable", symbol: "wifi.exclamationmark", detail: "The lyrics server couldn’t be reached. Try again later.")
                Button { lyrics.retry() } label: { Text("Try Again").frame(minHeight: 44) }
            case .loaded:
                EmptyView()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
            if let detail {
                Text(detail).font(.footnote).foregroundStyle(NowPlayingTextStyle.detail(colorScheme))
            }
        }
    }

    private func lyricsViewport(_ value: TrackLyrics) -> some View {
        let active = value.activeLine(at: playback.elapsed)
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView { lyricRows(value, active: active) }
                    .onChange(of: active?.id, initial: true) { _, id in
                        guard value.isSynced, following, !userScrolling, !voiceOver else { return }
                        Self.scroll(proxy, to: id, animated: !reduceMotion)
                    }
                    .onScrollPhaseChange { oldPhase, phase in
                        guard value.isSynced else { return }
                        if phase == .interacting {
                            following = false
                            userScrolling = true
                        } else if phase == .tracking {
                            userScrolling = true
                        } else if phase == .idle {
                            userScrolling = false
                            // A tap/hold with no drag may have crossed a line boundary.
                            if oldPhase == .tracking && following && !voiceOver {
                                Self.scroll(proxy, to: active?.id, animated: !reduceMotion)
                            }
                        }
                    }
                if value.isSynced && (!following || voiceOver) {
                    BackToNow {
                        following = true
                        Self.scroll(proxy, to: active?.id, animated: !reduceMotion && !voiceOver)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    /// In the unified scroll, timing still highlights the current line, but
    /// moving the whole player automatically would pull transport offscreen.
    /// Keep the explicit anchor reachable in the scroll view's safe-area inset.
    struct DocumentTools: View {
        @ObservedObject var lyrics: LyricsCoordinator
        let proxy: ScrollViewProxy
        @EnvironmentObject private var playback: PlaybackController
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

        var body: some View {
            if case .loaded(let value) = lyrics.state, value.isSynced {
                BackToNow {
                    LyricsPanel.scroll(proxy, to: value.activeLine(at: playback.elapsed)?.id,
                                       animated: !reduceMotion && !voiceOver)
                }
                .background(Color(.systemBackground))
            }
        }
    }

    private struct BackToNow: View {
        let action: () -> Void
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            Button(action: action) {
                Label("Back to Now", systemImage: "arrow.down.to.line")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(MediaColor.accent(colorScheme).opacity(0.14), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(MediaColor.accent(colorScheme))
            .padding(8)
            .frame(maxWidth: .infinity)
        }
    }

    private func lyricRows(_ value: TrackLyrics, active: LyricLine?) -> some View {
        LazyVStack(alignment: .leading, spacing: value.isSynced ? 18 : 10) {
            Color.clear.frame(height: 0).id(Anchor.start).accessibilityHidden(true)
            ForEach(value.lines) { line in
                let isActive = active?.id == line.id && !line.text.isEmpty
                lyricLine(line)
                    .font(value.isSynced ? .title3.weight(isActive ? .bold : .medium) : .body)
                    .foregroundStyle(lineColor(synced: value.isSynced, active: isActive))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(isActive ? [.isSelected] : [])
                    .id(Anchor.line(line.id))
            }
            Text("Lyrics · \(value.source)").font(.caption)
                .foregroundStyle(NowPlayingTextStyle.detail(colorScheme)).padding(.top, 12)
        }
        .padding(16)
    }

    private func lineColor(synced: Bool, active: Bool) -> Color {
        if active { return MediaColor.accent(colorScheme) }
        // Keep inactive lines subordinate without washing out the words on
        // the raised surface, in either system appearance.
        return synced ? Color.primary.opacity(0.70) : .primary
    }

    private static func scroll(_ proxy: ScrollViewProxy, to id: Int?, animated: Bool) {
        withAnimation(animated ? .easeInOut(duration: 0.28) : nil) {
            proxy.scrollTo(id.map(Anchor.line) ?? .start, anchor: id == nil ? .top : .center)
        }
    }

    @ViewBuilder private func lyricLine(_ line: LyricLine) -> some View {
        if line.text.isEmpty {
            Color.clear.frame(height: 12).accessibilityHidden(true)
        } else if let time = line.time, playback.seekable, playback.phase == .ready {
            Button {
                playback.seek(to: time, exact: true)
                following = !voiceOver
            } label: {
                Text(verbatim: line.text)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Seek to \(PlaybackText.time(time))")
        } else {
            Text(verbatim: line.text).textSelection(.enabled)
        }
    }
}
