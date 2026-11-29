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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var following = true
    @State private var userScrolling = false
    @State private var viewportSize = CGSize.zero
    @State private var measuredCue: CueSize?
    @State private var lastFollowTarget: FollowTarget?

    private struct CueSize: Equatable {
        let id: Int
        let height: CGFloat
    }

    private struct FollowTarget: Equatable {
        let id: Int?
        let viewport: CGSize
        let cueHeight: CGFloat?
        let topWhenUnmeasured: Bool

        var anchor: UnitPoint {
            // Center cues that fit; show the start of oversized or unmeasured AX cues.
            let alignTop = cueHeight.map { $0 > viewport.height } ?? topWhenUnmeasured
            return alignTop ? .top : .center
        }
    }

    private static func canMeasureEagerly(_ lines: [LyricLine]) -> Bool {
        guard lines.count <= 128 else { return false }
        // Budget expanded text too: several timestamps may reuse one long cue.
        var remaining = 16 * 1024
        for line in lines {
            let bytes = line.text.utf8.prefix(remaining + 1).count
            guard bytes <= remaining else { return false }
            remaining -= bytes
        }
        return true
    }
    private enum Anchor: Hashable { case start, line(Int) }
    private enum FocusMarker {
        static let inset: CGFloat = 8
        static let width: CGFloat = 3
        static let gutter: CGFloat = 8
        static let textInset = inset + width + gutter
    }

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
        .onChange(of: lyrics.state) { _, _ in
            following = true
            userScrolling = false
            lastFollowTarget = nil
        }
    }

    private var statusContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch lyrics.state {
            case .idle:
                if playback.phase == .loading {
                    Text("Lyrics will appear when the song is ready.")
                        .foregroundStyle(NowPlayingPalette.detail(colorScheme))
                } else {
                    findingLyrics
                }
            case .loading:
                findingLyrics
            case .instrumental:
                status("Instrumental", symbol: "music.note", detail: "This recording has no lyrics.")
            case .unavailable:
                status("No lyrics found", symbol: "quote.bubble", detail: preferences.lookUpOnline
                       ? nil : "Wharf didn’t find lyrics in the song file or a matching lyrics file.")
            case .failed:
                status("Lyrics unavailable", symbol: "wifi.exclamationmark", detail: "The lyrics server couldn’t be reached. Try again later.")
                Button { lyrics.retry() } label: {
                    Text("Try Again").frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .tint(MediaColor.accent(colorScheme))
            case .loaded:
                EmptyView()
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var findingLyrics: some View {
        ProgressView {
            Text("Finding lyrics…").foregroundStyle(NowPlayingPalette.detail(colorScheme))
        }
    }

    private func status(_ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
            if let detail {
                Text(detail).font(.footnote).foregroundStyle(NowPlayingPalette.detail(colorScheme))
            }
        }
    }

    private func lyricsViewport(_ value: TrackLyrics) -> some View {
        let active = value.activeLine(at: playback.elapsed)
        let isAX = dynamicTypeSize.isAccessibilitySize
        let measuresCue = value.isSynced && isAX && Self.canMeasureEagerly(value.lines)
        let cueHeight = measuresCue && measuredCue?.id == active?.id ? measuredCue?.height : nil
        let target = FollowTarget(id: active?.id, viewport: viewportSize, cueHeight: cueHeight,
                                  topWhenUnmeasured: isAX)
        let isLaidOut = viewportSize.height > 0 && (!measuresCue || active == nil || cueHeight != nil)
        let requested = value.isSynced && isLaidOut && following && !userScrolling && !voiceOver ? target : nil
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView { lyricRows(value, active: active, measuresCue: measuresCue) }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
                    .onChange(of: requested, initial: true) { _, request in
                        guard let request else { return }
                        let animate = lastFollowTarget.map {
                            $0.id != request.id && $0.viewport == request.viewport
                        } ?? false
                        lastFollowTarget = request
                        Self.scroll(proxy, to: request.id, anchor: request.anchor, animated: animate && !reduceMotion)
                    }
                    .onScrollPhaseChange { _, phase in
                        guard value.isSynced else { return }
                        if phase == .interacting {
                            following = false
                            userScrolling = true
                        } else if phase == .tracking {
                            userScrolling = true
                        } else if phase == .idle {
                            userScrolling = false
                        }
                    }
                if value.isSynced && (!following || voiceOver) {
                    BackToNow {
                        following = true
                        if voiceOver {
                            Self.scroll(proxy, to: target.id, anchor: isAX ? .top : .center, animated: false)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    /// Follow in the unified scroll only after an explicit request, since a
    /// cue jump can move the transport offscreen in a short window.
    struct DocumentTools: View {
        @ObservedObject var lyrics: LyricsCoordinator
        let proxy: ScrollViewProxy
        let scrollPhase: ScrollPhase
        @EnvironmentObject private var playback: PlaybackController
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
        @State private var following = false

        var body: some View {
            if case .loaded(let value) = lyrics.state, value.isSynced {
                let activeID = value.activeLine(at: playback.elapsed)?.id
                BackToNow {
                    following = !voiceOver
                    reveal(activeID)
                }
                .accessibilityIdentifier("nowPlaying.lyrics.document.backToNow")
                .background(NowPlayingPalette.surface(colorScheme))
                .onChange(of: activeID) { _, id in
                    guard following, !voiceOver, scrollPhase == .idle || scrollPhase == .animating else { return }
                    reveal(id)
                }
                .onChange(of: scrollPhase) { _, phase in
                    if phase == .interacting || phase == .decelerating { following = false }
                }
                .onChange(of: voiceOver) { _, _ in following = false }
                .onDisappear { following = false }
            }
        }

        private func reveal(_ id: Int?) {
            // Cue height is unknown in this lazy document. Start at the first word
            // even for a cue taller than the viewport, which remains scrollable.
            LyricsPanel.scroll(proxy, to: id, anchor: .top, animated: !reduceMotion && !voiceOver)
        }
    }

    private struct BackToNow: View {
        let action: () -> Void
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            Button(action: action) {
                Label("Back to Now", systemImage: "arrow.down.to.line")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(MediaColor.accent(colorScheme))
        }
    }

    private func lyricRows(_ value: TrackLyrics, active: LyricLine?, measuresCue: Bool = false) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0).id(Anchor.start).accessibilityHidden(true)
            Group {
                if measuresCue {
                    // At AX sizes, measure real wrapped rows before scrolling
                    // instead of depending on offscreen lazy height estimates.
                    VStack(alignment: .leading, spacing: 12) {
                        lyricContent(value, active: active, measuresCue: true)
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: value.isSynced ? 12 : 10) {
                        lyricContent(value, active: active, measuresCue: false)
                    }
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.leading, value.isSynced ? 0 : FocusMarker.textInset)
            .padding(.vertical, 20)
        }
    }

    @ViewBuilder
    private func lyricContent(_ value: TrackLyrics, active: LyricLine?, measuresCue: Bool) -> some View {
        ForEach(value.lines) { line in
            let isActive = active?.id == line.id && !line.text.isEmpty
            lyricLine(line, synced: value.isSynced, active: isActive)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    if measuresCue && active?.id == line.id {
                        Color.clear
                            .onGeometryChange(for: CueSize.self) {
                                CueSize(id: line.id, height: $0.size.height)
                            } action: { measuredCue = $0 }
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityAddTraits(isActive ? [.isSelected] : [])
                .id(Anchor.line(line.id))
        }
        Text("Lyrics · \(value.source)").font(.caption)
            .foregroundStyle(NowPlayingPalette.detail(colorScheme))
            .padding(.leading, value.isSynced ? FocusMarker.textInset : 0)
            .padding(.top, 12)
    }

    private static func scroll(_ proxy: ScrollViewProxy, to id: Int?, anchor: UnitPoint, animated: Bool) {
        withAnimation(animated ? .easeInOut(duration: 0.28) : nil) {
            proxy.scrollTo(id.map(Anchor.line) ?? .start, anchor: id == nil ? .top : anchor)
        }
    }

    @ViewBuilder private func lyricLine(_ line: LyricLine, synced: Bool, active: Bool) -> some View {
        if line.text.isEmpty {
            Color.clear.frame(height: 12).accessibilityHidden(true)
        } else if synced, let time = line.time, playback.seekable, playback.phase == .ready {
            Button {
                playback.seek(to: time, exact: true)
                following = !voiceOver
            } label: {
                timedText(line.text, active: active)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: line.text))
            .accessibilityHint("Seek to \(PlaybackText.time(time))")
        } else if synced {
            timedText(line.text, active: active).textSelection(.enabled)
        } else {
            Text(verbatim: line.text).font(.body).textSelection(.enabled)
        }
    }

    private func timedText(_ line: String, active: Bool) -> some View {
        let ink = active ? MediaColor.accent(colorScheme) : NowPlayingPalette.timedNeighbor(colorScheme)
        let text = Text(verbatim: line)
        return HStack(alignment: .firstTextBaseline, spacing: FocusMarker.gutter) {
            Capsule()
                .fill(active ? ink : Color.clear)
                .frame(width: FocusMarker.width, height: 20)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                .accessibilityHidden(true)
            ZStack(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
                // Reserve the bold text's height so a wrap doesn't move the other rows.
                text.font(.title2.bold()).hidden().accessibilityHidden(true)
                text.font(.title2.weight(active ? .bold : .medium))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, FocusMarker.inset)
        .foregroundStyle(ink)
    }
}
