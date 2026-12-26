import SwiftUI
import UIKit

private enum LyricsInk {
    static let past = Color(WharfColor.dynamicUIColor(light: 0x6D6E76, dark: 0x9A9BA3,
                                                      increasedLight: 0x565963, increasedDark: 0xA8ABB2))
    static let future = Color(WharfColor.dynamicUIColor(light: 0x51545E, dark: 0xC2C3CA,
                                                        increasedLight: 0x36383F, increasedDark: 0xE3E3E8))
}

/// Adapted from Telisten 78b7506 LyricsPanel (Copyright (c) 2026 Kitta
/// Ltd, BSD-3-Clause; full license in LyricsService.swift).
/// Embedded in Wharf's existing Now Playing, preserving its transport.
struct LyricsPanel: View {
    @ObservedObject var lyrics: LyricsCoordinator
    let playbackStatus: NowPlayingStatus
    /// At tight sizes the player scrolls as one document, without an inner viewport.
    var sharesPlayerScroll = false
    @Binding var showingKaraoke: Bool
    @ObservedObject private var preferences = LyricsPreferences.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var detailInk: Color {
        contrast == .increased ? WharfColor.mutedForeground : NowPlayingPalette.detail(colorScheme)
    }

    var body: some View {
        let state = playbackStatus.visibleLyrics(lyrics.state)
        Group {
            switch state {
            case .idle:
                EmptyView()
            case .loaded(let value):
                let showsTiming = value.savedSync != nil || (lyrics.canSync && LyricModelController.shared.isAvailable)
                LyricsReader(value: value, sharesPlayerScroll: sharesPlayerScroll,
                             timing: showsTiming ? lyrics : nil, showingKaraoke: $showingKaraoke)
            default:
                if sharesPlayerScroll {
                    statusContent(state)
                } else {
                    ScrollView { statusContent(state) }
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statusContent(_ state: LyricsLoadState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch state {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Finding lyrics…").font(.subheadline).foregroundStyle(detailInk)
                }
            case .instrumental:
                status("Instrumental", symbol: "music.note", detail: "This recording has no lyrics.")
            case .unavailable:
                status("No lyrics found", symbol: "quote.bubble", detail: preferences.lookUpOnline
                       ? nil : "Wharf didn’t find lyrics in the song file or a matching lyrics file.")
            case .failed:
                status("Lyrics unavailable", symbol: "exclamationmark.triangle", detail: "Wharf couldn’t load the lyrics.")
                Button { lyrics.retry() } label: {
                    Text("Try Again").frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .tint(MediaColor.accent(colorScheme))
                .accessibilityHint("Tries to load the lyrics again.")
            case .idle, .loaded:
                EmptyView()
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
            if let detail {
                Text(detail).font(.footnote).foregroundStyle(detailInk)
            }
        }
    }

    struct DocumentTools: View {
        @ObservedObject var lyrics: LyricsCoordinator
        let proxy: ScrollViewProxy
        let scrollPhase: ScrollPhase
        let paneHeight: CGFloat

        var body: some View {
            if case .loaded(let value) = lyrics.state {
                LoadedLyricsPanel.DocumentTools(value: value, proxy: proxy, scrollPhase: scrollPhase, paneHeight: paneHeight)
            }
        }
    }
}

/// The offline reader gets this same entry point, with no lookup or model controls.
struct LyricsReader: View {
    let value: TrackLyrics
    let sharesPlayerScroll: Bool
    var timing: LyricsCoordinator?
    @Binding var showingKaraoke: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @EnvironmentObject private var playback: PlaybackController

    var body: some View {
        let item = playback.itemID
        let stacked = typeSize >= .xxLarge || timing?.syncIssue != nil || (timing?.syncPhase ?? .idle) != .idle
        let actions = stacked ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
                              : AnyLayout(HStackLayout(spacing: 12))
        VStack(alignment: .leading, spacing: 0) {
            if value.hasKaraokeLyrics {
                actions {
                    if let timing { LyricSyncRow(lyrics: timing, value: value) }
                    Button {
                        if item == playback.itemID { showingKaraoke = true }
                    } label: {
                        Label("Karaoke", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WharfColor.accent)
                    .layoutPriority(1)
                    .accessibilityIdentifier("nowPlaying.lyrics.karaoke")
                    .accessibilityHint("Shows lyrics full screen without changing playback.")
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            // Only the remaining space is a viewport. In compact layouts both
            // the row and the lyrics belong to the existing player document.
            LoadedLyricsPanel(value: value, sharesPlayerScroll: sharesPlayerScroll, topInset: 8)
        }
    }
}

/// A manual reading position belongs to one player item, not to a particular
/// ScrollView. Never carry it into the next song or use it to seek the player.
@MainActor @Observable final class LyricReadingPosition {
    private var item: UUID?
    private var line: Int?
    func anchor(for token: UUID) -> LoadedLyricsPanel.Anchor? {
        guard item == token, let line else { return nil }
        return .line(line)
    }
    func remember(_ id: Int, for token: UUID) { item = token; line = id }
    func follow() { item = nil; line = nil }

    private(set) var karaokeReturns = 0
    func returnFromKaraoke() {
        follow()
        karaokeReturns += 1
    }
}

/// Renders already-loaded words only. The cached audio pilot can use this
/// reader without observing the lookup coordinator or its preferences.
struct LoadedLyricsPanel: View {
    let value: TrackLyrics
    let sharesPlayerScroll: Bool
    var topInset: CGFloat = 20
    var karaoke: KaraokeCue?
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(LyricReadingPosition.self) private var reading: LyricReadingPosition?
    @State private var following = true
    @State private var userScrolling = false
    @State private var viewportSize = CGSize.zero
    @State private var backHeight: CGFloat = 0
    @State private var measuredCue: CueSize?
    @State private var lastFollowTarget: FollowTarget?

    private var manualReveal: Bool { voiceOver || UIAccessibility.isSwitchControlRunning }

    private struct CueSize: Equatable {
        let id: Int
        let height: CGFloat
    }

    private struct CueMeasurement: View {
        let id: Int
        @Binding var size: CueSize?

        var body: some View {
            Color.clear
                .onGeometryChange(for: CueSize.self) { [id] geometry in
                    CueSize(id: id, height: geometry.size.height)
                } action: { size = $0 }
                .accessibilityHidden(true)
        }
    }

    private struct FollowTarget: Equatable {
        let id: Int?
        let viewport: CGSize
        let anchor: UnitPoint

        func advances(from previous: FollowTarget?) -> Bool {
            guard let previous, let id, viewport == previous.viewport else { return false }
            return id == (previous.id ?? -1) + 1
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

    enum Anchor: Hashable { case start, line(Int) }
    private enum Emphasis {
        case past, current, synced, future

        var active: Bool { self == .current || self == .synced }

        var ink: Color {
            switch self {
            case .past: LyricsInk.past
            case .current: WharfColor.accent
            case .synced: .primary
            case .future: LyricsInk.future
            }
        }

        var weight: Font.Weight {
            switch self {
            case .past: .regular
            case .current, .synced: .bold
            case .future: .medium
            }
        }

        var rubyWeight: UIFont.Weight {
            switch self {
            case .past: .regular
            case .current, .synced: .bold
            case .future: .medium
            }
        }
    }

    private enum FocusMarker {
        static let inset: CGFloat = 8
        static let width: CGFloat = 3
        static let gutter: CGFloat = 8
        static let textInset = inset + width + gutter
    }

    /// A half-open aligned cue can end without an LRC gap marker. Keep its
    /// scroll anchor through the rest, including on seek or reopen. Emphasis
    /// below still checks the interval end, so this row is past, not selected.
    private static func viewportLine(in value: TrackLyrics, at position: Double) -> LyricLine? {
        let current = value.activeLine(at: position)
        guard current == nil, position.isFinite, let saved = value.savedSync, saved.useSyncedTiming else {
            return current
        }
        for index in saved.alignment.lines.indices.reversed() {
            if let timing = saved.alignment.lines[index], timing.end <= position { return value.lines[index] }
        }
        return nil // Intro, not a rest between cues.
    }

    var body: some View {
        let active = karaoke?.anchor ?? Self.viewportLine(in: value, at: playback.lyricPosition)
        if sharesPlayerScroll {
            lyricRows(active: active)
        } else if value.isSynced {
            lyricsViewport(active: active)
        } else {
            ScrollView { lyricRows(active: nil) }
        }
    }

    private func lyricsViewport(active: LyricLine?) -> some View {
        let eager = Self.canMeasureEagerly(value.lines)
        let cueHeight = measuredCue?.id == active?.id ? measuredCue?.height : nil
        // A long cue should start at its first word. For a lazy, offscreen
        // AX row, prefer the start until the actual wrapped height is known.
        let visibleHeight = viewportSize.height - (manualReveal ? backHeight : 0)
        // Leave room below the large current line for the next one. A long
        // wrapped line always starts in view, even in a short landscape pane.
        let limit = karaoke == nil ? visibleHeight : visibleHeight * 0.55
        let alignTop = cueHeight.map { $0 > limit } ?? dynamicTypeSize.isAccessibilitySize
        let anchor = karaoke == nil ? UnitPoint.center : UnitPoint(x: 0.5, y: 0.28)
        let target = FollowTarget(id: active?.id, viewport: viewportSize, anchor: alignTop ? .top : anchor)
        let isLaidOut = viewportSize.height > 0 && (!eager || active == nil || cueHeight != nil)
        // During a seek the scrubber may already show the proposed position;
        // wait for the player’s lyric clock before moving to the new row.
        let seeking = playback.elapsed != playback.lyricPosition
        // Opening Karaoke is an explicit reveal. Do it once with VoiceOver or
        // Switch Control, then keep the reader still until Back to Now.
        let reveal = !manualReveal || (karaoke != nil && lastFollowTarget == nil)
        let requested = isLaidOut && following && reading?.anchor(for: playback.itemID) == nil && !seeking && !userScrolling && reveal ? target : nil
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView { lyricRows(active: active, eager: eager) }
                    .onAppear {
                        guard let anchor = reading?.anchor(for: playback.itemID), !manualReveal else { return }
                        following = false
                        proxy.scrollTo(anchor, anchor: .top)
                    }
                    .onChange(of: reading?.karaokeReturns) { _, _ in
                        lastFollowTarget = nil
                        userScrolling = false
                        following = !manualReveal
                        Self.scroll(proxy, to: target.id, anchor: target.anchor, animated: false)
                    }
                    .onChange(of: seeking) { _, pending in
                        if pending { lastFollowTarget = nil }
                    }
                    .onChange(of: requested, initial: true) { _, request in
                        guard let request else { return }
                        let animate = request.advances(from: lastFollowTarget)
                        lastFollowTarget = request
                        Self.scroll(proxy, to: request.id, anchor: request.anchor, animated: animate && !reduceMotion)
                    }
                    .onScrollPhaseChange { _, phase in
                        if phase == .interacting || phase == .decelerating {
                            following = false
                            userScrolling = true
                        } else if phase == .tracking {
                            userScrolling = true
                        } else if phase == .idle {
                            userScrolling = false
                        }
                    }
                if !following || manualReveal {
                    BackToNow {
                        userScrolling = false
                        reading?.follow()
                        following = true
                        if manualReveal {
                            Self.scroll(proxy, to: target.id, anchor: target.anchor, animated: false)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { backHeight = $0 }
                }
            }
            .frame(maxHeight: .infinity)
            // Adding Back to Now must not change the leading spacer under
            // the reader’s finger. Measure the whole slot, not just the scroll.
            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
        }
    }

    /// Follow in the unified scroll only after an explicit request, since a
    /// cue jump can move the transport offscreen in a short window.
    struct DocumentTools: View {
        let value: TrackLyrics
        let proxy: ScrollViewProxy
        let scrollPhase: ScrollPhase
        let paneHeight: CGFloat
        @EnvironmentObject private var playback: PlaybackController
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
        @Environment(LyricReadingPosition.self) private var reading: LyricReadingPosition?
        @State private var following = false
        @State private var backSize = CGSize.zero
        @State private var measuredCue: CueSize?
        @State private var lastFollowTarget: FollowTarget?
        private var manualReveal: Bool { voiceOver || UIAccessibility.isSwitchControlRunning }

        var body: some View {
            if value.isSynced {
                let active = LoadedLyricsPanel.viewportLine(in: value, at: playback.lyricPosition)
                let viewport = CGSize(width: backSize.width, height: max(0, paneHeight - backSize.height))
                let height = measuredCue?.id == active?.id ? measuredCue?.height : nil
                let top = height.map { $0 > viewport.height } ?? true
                let target = FollowTarget(id: active?.id, viewport: viewport, anchor: top ? .top : .center)
                let ready = active == nil || active?.text.isEmpty == true || height != nil
                let seeking = playback.elapsed != playback.lyricPosition
                let canMove = scrollPhase == .idle || scrollPhase == .animating
                let requested = ready && canMove && following && !manualReveal && !seeking ? target : nil
                BackToNow {
                    if manualReveal || following {
                        LoadedLyricsPanel.scroll(proxy, to: target.id, anchor: target.anchor, animated: false)
                    }
                    following = !manualReveal
                }
                .accessibilityIdentifier("nowPlaying.lyrics.document.backToNow")
                .onGeometryChange(for: CGSize.self) { $0.size } action: { backSize = $0 }
                .background {
                    // The document is lazy: the active row can be far offscreen.
                    // Measure just that row at the same width, outside the layout.
                    if let active, !active.text.isEmpty {
                        let line = LyricWordText(active.text, showsReadings: value.savedSync != nil)
                        LoadedLyricsPanel.timedText(line, emphasis: .current)
                            .frame(maxWidth: 520)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden().accessibilityHidden(true)
                            .background { CueMeasurement(id: active.id, size: $measuredCue) }
                    }
                }
                .background(NowPlayingPalette.surface(colorScheme))
                .onChange(of: seeking) { _, pending in
                    if pending { lastFollowTarget = nil }
                }
                .onChange(of: requested) { _, request in
                    guard let request else { return }
                    let animate = request.advances(from: lastFollowTarget)
                    lastFollowTarget = request
                    LoadedLyricsPanel.scroll(proxy, to: request.id, anchor: request.anchor, animated: animate && !reduceMotion)
                }
                .onChange(of: scrollPhase) { _, phase in
                    if phase == .interacting || phase == .decelerating { following = false }
                }
                .onChange(of: reading?.karaokeReturns) { _, _ in
                    if manualReveal {
                        LoadedLyricsPanel.scroll(proxy, to: target.id, anchor: target.anchor, animated: false)
                    } else {
                        following = true
                    }
                }
                .onChange(of: manualReveal) { _, _ in following = false }
                .onDisappear { following = false }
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
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(MediaColor.accent(colorScheme))
            .accessibilityHint("Shows the current line without changing playback.")
        }
    }

    private func lyricRows(active: LyricLine?, eager: Bool = false) -> some View {
        // Anchor an intro just above the words, *after* the centering space.
        let edgeSpace = value.isSynced ? max(topInset, (viewportSize.height - 44) / 2) : topInset
        let spacing: CGFloat = karaoke == nil ? (value.isSynced ? 12 : 10) : (viewportSize.height < 300 ? 12 : 22)
        return VStack(spacing: 0) {
            Color.clear.frame(height: topInset).id(Anchor.start).accessibilityHidden(true)
            Group {
                if eager {
                    // Use actual wrapped heights rather than offscreen estimates
                    // for typical songs. Long documents stay lazy.
                    VStack(alignment: .leading, spacing: spacing) {
                        lyricContent(active: active)
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: spacing) {
                        lyricContent(active: active)
                    }
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.leading, value.isSynced || karaoke != nil ? 0 : FocusMarker.textInset)

            ZStack(alignment: .topLeading) {
                if sharesPlayerScroll && value.isSynced {
                    // The controls already provide room above the first cue.
                    Color.clear.containerRelativeFrame(.vertical) { height, _ in height / 2 }
                        .accessibilityHidden(true)
                }
                Text("Lyrics · \(value.source)").font(.caption)
                    .foregroundStyle(contrast == .increased ? WharfColor.mutedForeground : NowPlayingPalette.detail(colorScheme))
                    .padding(.leading, FocusMarker.textInset)
                    .padding(.top, value.isSynced ? 24 : 22)
                    .padding(.bottom, 20)
            }
            .frame(maxWidth: .infinity, minHeight: karaoke == nil ? edgeSpace : edgeSpace * 1.5, alignment: .topLeading)
        }
        // Even a one-line song can start at the top before its first cue.
        .frame(minHeight: viewportSize.height, alignment: .top)
        .padding(.top, edgeSpace - topInset)
    }

    @ViewBuilder
    private func lyricContent(active: LyricLine?) -> some View {
        // The playback clock chooses the word. The scroll target stays a line,
        // even when the current line contains a rest between verified words.
        let item = playback.itemID
        let highlight = if let karaoke {
            karaoke.highlight
        } else {
            value.savedSync?.highlight(at: playback.lyricPosition)
        }
        ForEach(value.lines) { line in
            let role = emphasis(for: line, active: active)
            let word = role == .synced && highlight?.sequence == line.id ? highlight?.word : nil
            Group {
                if line.text.isEmpty {
                    Color.clear.frame(height: 12).accessibilityHidden(true)
                } else if let karaoke {
                    let lyric = LyricWordText(line.text, showsReadings: true)
                    let range = lyric.validatedRange(word.map { NSRange(location: $0.location, length: $0.length) })
                    KaraokeLine(lyric: lyric, range: range, ink: word != nil && range == nil ? WharfColor.accent : role.ink,
                                current: role.active, next: karaoke.next?.id == line.id, timed: value.isSynced,
                                time: seekTime(line)) { time in
                        if playback.itemID == item { seek(to: time) }
                    }
                } else {
                    lyricLine(line, emphasis: role, word: word)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if !sharesPlayerScroll && active?.id == line.id {
                    CueMeasurement(id: line.id, size: $measuredCue)
                }
            }
            .onGeometryChange(for: Bool.self) { geometry in
                let rect = geometry.frame(in: .scrollView(axis: .vertical))
                return rect.minY <= 20 && rect.maxY > 20
            } action: { atTop in
                if atTop, userScrolling, !following { reading?.remember(line.id, for: playback.itemID) }
            }
            .accessibilityAddTraits(role.active ? [.isSelected] : [])
            .id(Anchor.line(line.id))
        }
    }

    private static func scroll(_ proxy: ScrollViewProxy, to id: Int?, anchor: UnitPoint, animated: Bool) {
        withAnimation(animated ? .easeInOut(duration: 0.28) : nil) {
            proxy.scrollTo(id.map(Anchor.line) ?? .start, anchor: id == nil ? .top : anchor)
        }
    }

    private func emphasis(for line: LyricLine, active: LyricLine?) -> Emphasis {
        guard value.isSynced else { return .future }
        if playback.lyricsAtEnd { return .past }
        if let karaoke, line.id != karaoke.current?.id {
            return (line.time ?? .infinity) <= playback.lyricPosition ? .past : .future
        }
        guard let active else { return .future }
        guard line.id == active.id, !line.text.isEmpty else {
            return line.id < active.id ? .past : .future
        }
        guard let saved = value.savedSync, saved.useSyncedTiming else { return .current }
        guard line.time != nil else { return .future }
        guard let index = saved.original.lines.firstIndex(where: { $0.sequence == line.id }),
              saved.original.lines[index].text.utf8.elementsEqual(line.text.utf8),
              saved.alignment.lines.indices.contains(index),
              let timing = saved.alignment.lines[index] else { return .current }
        if playback.lyricPosition < timing.start { return .future }
        if playback.lyricPosition >= timing.end { return .past }
        return .synced
    }

    private func seekTime(_ line: LyricLine) -> Double? {
        guard let time = line.time, playback.seekable, playback.phase == .ready,
              time >= 0, time < Double(Int64.max), time <= (playback.duration ?? time) else { return nil }
        return time
    }

    private func seek(to time: Double) {
        if !sharesPlayerScroll {
            lastFollowTarget = nil
            userScrolling = false
            following = !manualReveal
            reading?.follow()
        }
        playback.seek(to: time, exact: true)
    }

    @ViewBuilder private func lyricLine(_ line: LyricLine, emphasis: Emphasis, word: SyncedLyricsStore.Word?) -> some View {
        let lyric = LyricWordText(line.text, showsReadings: value.savedSync != nil)
        let range = lyric.validatedRange(word.map { NSRange(location: $0.location, length: $0.length) })
        if !value.isSynced || (value.savedSync != nil && line.time == nil) {
            Group {
                if lyric.ruby.isEmpty {
                    Text(verbatim: line.text).font(.body).textSelection(.enabled)
                } else {
                    LyricRubyText(line: lyric, range: nil, ink: .primary, weight: .regular, selectable: true, plain: true)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, value.isSynced ? FocusMarker.textInset : 0)
        } else if let time = seekTime(line) {
            let seek = Button { self.seek(to: time) } label: {
                Self.timedText(lyric, emphasis: emphasis, range: range).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(lyric.accessibilityLabel)
            .accessibilityHint("Seeks to \(PlaybackSpeech.duration(time)).")
            if lyric.ruby.isEmpty {
                seek
            } else {
                seek.contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = line.text }
                }
            }
        } else {
            Self.timedText(lyric, emphasis: emphasis, range: range, selectable: true).textSelection(.enabled)
        }
    }

    private static func timedText(_ line: LyricWordText, emphasis: Emphasis, range: NSRange? = nil,
                                  selectable: Bool = false) -> some View {
        Group {
            if line.ruby.isEmpty {
                let text = line.text(highlighting: range)
                // Use the smaller neighbour face only when even the bold line fits
                // unwrapped. A wrapping group keeps the title2 measure at every cue.
                ViewThatFits(in: .horizontal) {
                    lineBox(text, emphasis: emphasis, wraps: false)
                    lineBox(text, emphasis: emphasis, wraps: true)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: FocusMarker.gutter) {
                    marker(emphasis)
                    LyricRubyText(line: line, range: range, ink: emphasis.ink, weight: emphasis.rubyWeight,
                                  selectable: selectable)
                        .allowsHitTesting(selectable)
                        .accessibilityHidden(!selectable)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, FocusMarker.inset)
        .frame(maxWidth: .infinity, minHeight: line.ruby.isEmpty ? 44 : 62, alignment: .leading)
        .foregroundStyle(emphasis.ink)
    }

    private static func marker(_ emphasis: Emphasis) -> some View {
        Capsule()
            .fill(emphasis.active ? WharfColor.accent : Color.clear)
            .frame(width: FocusMarker.width, height: 20)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            .accessibilityHidden(true)
    }

    private static func lineBox(_ text: Text, emphasis: Emphasis, wraps: Bool) -> some View {
        let face: Font = wraps || emphasis.active ? .title2 : .title3
        return HStack(alignment: .firstTextBaseline, spacing: FocusMarker.gutter) {
            marker(emphasis)
            ZStack(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
                text.font(.title2.bold()).hidden().accessibilityHidden(true)
                text.font(face.weight(emphasis.weight))
            }
        }
    }
}
