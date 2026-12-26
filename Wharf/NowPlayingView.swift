import SwiftUI
import UIKit

enum LyricsInk {
    static let action = WharfColor.dynamic(light: 0x005AC1, dark: 0x78B5FF)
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

/// Standalone cached lyrics share this reader without lookup or timing controls.
struct LyricsReader: View {
    let value: TrackLyrics
    let sharesPlayerScroll: Bool
    var timing: LyricsCoordinator?
    @Binding var showingKaraoke: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @EnvironmentObject private var playback: PlaybackController
    @ScaledMetric(relativeTo: .subheadline) private var fullRowWidth: CGFloat = 328
    @State private var narrowRow = false

    var body: some View {
        let item = playback.itemID
        let options = TrackReadingActions(readings: playback.readings)
        let stacked = typeSize >= .xxLarge || timing?.syncIssue != nil || (timing?.syncPhase ?? .idle) != .idle
            || (timing != nil && narrowRow && options.isAvailable)
        let actions = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                              : AnyLayout(HStackLayout(spacing: 12))
        VStack(alignment: .leading, spacing: 0) {
            if value.hasKaraokeLyrics {
                actions {
                    if let timing { LyricSyncRow(lyrics: timing, value: value) }
                    HStack(spacing: 6) {
                        options.tint(LyricsInk.action)
                        if timing == nil, options.isAvailable { Spacer(minLength: 0) }
                        Button {
                            if item == playback.itemID { showingKaraoke = true }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "viewfinder").font(.body).accessibilityHidden(true)
                                Text("Karaoke").font(.subheadline.weight(.semibold))
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Karaoke")
                        .accessibilityIdentifier("nowPlaying.lyrics.karaoke")
                        .accessibilityHint("Shows lyrics full screen without changing playback.")
                    }
                    .foregroundStyle(LyricsInk.action)
                    .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, alignment: stacked && timing != nil ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: Bool.self) { [fullRowWidth] in
                    $0.size.width < fullRowWidth
                } action: { narrowRow = $0 }
                TrackReadingStatus(readings: playback.readings)
                Divider()
            }
            // Only the remaining space is a viewport. In compact layouts both
            // the row and the lyrics belong to the existing player document.
            LoadedLyricsPanel(value: value, sharesPlayerScroll: sharesPlayerScroll, topInset: 8,
                              covered: showingKaraoke)
                .accessibilityHidden(showingKaraoke)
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
    var covered = false
    var karaoke: KaraokeCue?
    var poster: PosterFrame?
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(LyricReadingPosition.self) private var reading: LyricReadingPosition?
    @State private var following = true
    @State private var userScrolling = false
    @State private var viewportSize = CGSize.zero
    @ScaledMetric(relativeTo: .title2) private var upcomingSize: CGFloat = 23
    @State private var backHeight: CGFloat = 0
    @State private var measuredCue: CueSize?
    @State private var lastFollowTarget: FollowTarget?

    private var manualReveal: Bool { voiceOver || UIAccessibility.isSwitchControlRunning }

    private struct CueSize: Equatable {
        let id: Int
        let readings: UUID?
        let height: CGFloat
    }

    private struct CueMeasurement: View {
        let id: Int
        let readings: UUID?
        @Binding var size: CueSize?

        var body: some View {
            Color.clear
                .onGeometryChange(for: CueSize.self) { [id, readings] geometry in
                    CueSize(id: id, readings: readings, height: geometry.size.height)
                } action: { size = $0 }
                .id(readings) // Re-measure even when only preceding lines rewrapped.
                .accessibilityHidden(true)
        }
    }

    // A show/hide can change wrapping above the current line even if its
    // own height is identical. Re-anchor after layout, never as a cue advance.
    private struct FollowTarget: Equatable {
        let id: Int?
        let readings: UUID?
        let viewport: CGSize
        let anchor: UnitPoint

        func advances(from previous: FollowTarget?) -> Bool {
            guard let previous, let id, viewport == previous.viewport, readings == previous.readings else { return false }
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

        func ink(karaoke: Bool) -> Color {
            switch self {
            case .past: karaoke ? KaraokePalette.past : LyricsInk.past
            case .current, .synced: karaoke ? .white : .primary
            case .future: karaoke ? KaraokePalette.next : LyricsInk.future
            }
        }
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
        } else if let poster, let karaoke {
            GeometryReader { bounds in
                let seam = bounds.lyricDivision.flatMap { $0.height > $0.width ? $0 : nil }
                let panes = LyricMVPanes(width: bounds.size.width, division: seam, mirrored: layoutDirection == .rightToLeft)
                let width = max(1, (seam?.minX ?? bounds.size.width) - (seam != nil ? 12 : 0))
                let room = CGSize(width: panes?.left ?? width, height: bounds.size.height)
                if following, !manualReveal, !userScrolling, !playback.lyricsAtEnd,
                   dynamicTypeSize <= .accessibility1, room.height >= 96, width >= 170, seam == nil || panes != nil,
                   (poster.cue.current?.spoken.count ?? 0) <= 72 {
                    ViewThatFits(in: .vertical) {
                        posterStage(poster, cue: karaoke, size: room, panes: panes)
                        posterReader(active: active, width: width)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                } else {
                    posterReader(active: active, width: width)
                }
            }
        } else if value.isSynced {
            lyricsViewport(active: active)
        } else {
            ScrollView { lyricRows(active: nil) }
        }
    }

    private func posterReader(active: LyricLine?, width: CGFloat) -> some View {
        lyricsViewport(active: active)
            .frame(width: width)
            .background(KaraokePalette.base, in: RoundedRectangle(cornerRadius: 16))
    }

    // Budget for the preview before laying out a single glyph on the poster.
    // Hold two rows at larger sizes, even between cues. At regular sizes a
    // one-row preview keeps the existing composition. Only the preview elides.
    static func previewHeight(_ line: LyricWordText?, fontSize: CGFloat, width: CGFloat, enlarged: Bool) -> CGFloat {
        let normal = max(44, ceil(fontSize * 2.05))
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let ruby = line?.ruby.isEmpty == false
        let wraps = enlarged || ruby || (line.map { ($0.source as NSString).size(withAttributes: [.font: font]).width > width } ?? false)
        guard wraps else { return normal }
        let row = ceil(font.lineHeight) + (ruby ? ceil(fontSize * 0.52) + 3 : 0)
        return 2 * row + 3 * LyricRubyText.Reader.ruleSpace + 2
    }

    // Horizontal division is handled by the parent layout. In book pose the
    // measures share a single current-line control, never two separate cues.
    private func posterStage(_ frame: PosterFrame, cue: KaraokeCue, size: CGSize, panes: LyricMVPanes?) -> some View {
        let item = playback.itemID
        let short = size.height < 285
        let nextSize = min(upcomingSize, short ? 20 : 34)
        let gap: CGFloat = short ? 2 : 14
        let stage = frame.stage(for: cue)
        let nextText = frame.holdsBand ? frame.cue.current : frame.cue.next
        let cueHeight = Self.previewHeight(nextText, fontSize: nextSize, width: size.width,
                                           enlarged: dynamicTypeSize > .large && !short)
        // Keep the printed page in the same bounds when the final band clears.
        let reservation = cueHeight + gap
        // ViewThatFits uses the unabridged reader if two rows would cost
        // more than half the usual stage or the current line needs more room.
        let normal = max(44, size.height - 3 * gap - max(44, ceil(nextSize * 2.05)))
        let bounds = CGSize(width: size.width, height: max(44, normal / 2, size.height - reservation - 2 * gap))
        let pages = (frame.direction.theme == 1 ? panes : nil).flatMap { measures in
            frame.cue.current.flatMap {
                LyricMVPages(lyric: $0, groups: frame.cue.groups, scene: frame.direction.scene, panes: measures)
            }
        }
        let partition = frame.direction.theme == 1 ? pages?.panes : panes
        return VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: gap)
            if let line = stage.line, let lyric = frame.cue.current {
                // Halfway through the change the *visual* band has moved on.
                // Keep the upcoming label on the real next cue until its onset.
                let duplicate = !stage.selected && stage.band?.id == line.id
                let label = stage.selected ? Text("Now: \(lyric.accessibilityLabel)") :
                    (!duplicate && cue.next?.id == line.id ? Text("Next line: \(lyric.accessibilityLabel)") : lyric.accessibilityLabel)
                lyricAction(line, item: item, lyric: lyric, label: label, panes: partition, duplicate: duplicate) {
                    LyricPosterLine(lyric: lyric, frame: frame, stage: bounds, pages: pages, printPanes: partition)
                        .frame(width: partition?.width ?? size.width)
                }
                .accessibilityAddTraits(stage.selected ? [.isSelected] : [])
            }
            Spacer(minLength: gap)
            if let line = stage.band, let lyric = nextText {
                let label = cue.next?.id == line.id ? Text("Next line: \(lyric.accessibilityLabel)") : lyric.accessibilityLabel
                lyricAction(line, item: item, lyric: lyric, label: label) {
                    LyricRubyText(line: lyric, range: nil, ink: panes == nil ? frame.band.ink.color : frame.band.muted.color,
                                  weight: .semibold, selectable: false, scaledFontSize: nextSize,
                                  karaoke: true, centered: false, posterPreview: true)
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false).accessibilityHidden(true)
                        .frame(maxWidth: .infinity, minHeight: cueHeight, alignment: .leading)
                }
                .frame(width: size.width)
                .padding(.bottom, gap)
            } else {
                Color.clear.frame(height: reservation).accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(panes.map { AnyShape($0) } ?? AnyShape(Rectangle()))
        .environment(\.layoutDirection, panes == nil ? layoutDirection : .leftToRight)
        .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { event in
            guard abs(event.translation.height) > abs(event.translation.width) else { return }
            lastFollowTarget = nil
            following = false
        })
        .transaction { $0.animation = nil }
    }

    private func lyricsViewport(active: LyricLine?) -> some View {
        let eager = Self.canMeasureEagerly(value.lines)
        let readings = playback.readings.visibleSelection
        let cueHeight = measuredCue?.id == active?.id && measuredCue?.readings == readings ? measuredCue?.height : nil
        // A long cue should start at its first word. For a lazy, offscreen
        // AX row, prefer the start until the actual wrapped height is known.
        let visibleHeight = viewportSize.height - (manualReveal ? backHeight : 0)
        // Leave room below the large current line for the next one. A long
        // wrapped line always starts in view, even in a short landscape pane.
        let limit = karaoke == nil ? visibleHeight : visibleHeight * 0.55
        let alignTop = (karaoke != nil && visibleHeight < 250) || (cueHeight.map { $0 > limit } ?? dynamicTypeSize.isAccessibilitySize)
        let anchor = karaoke == nil ? UnitPoint.center : UnitPoint(x: 0.5, y: 0.43)
        let target = FollowTarget(id: active?.id, readings: readings, viewport: viewportSize, anchor: alignTop ? .top : anchor)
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
                        if poster != nil, !following, !manualReveal {
                            Self.scroll(proxy, to: target.id, anchor: target.anchor, animated: false)
                            return
                        }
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
                    BackToNow(karaoke: karaoke != nil) {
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
                let readings = playback.readings.visibleSelection
                let height = measuredCue?.id == active?.id && measuredCue?.readings == readings ? measuredCue?.height : nil
                let top = height.map { $0 > viewport.height } ?? true
                let target = FollowTarget(id: active?.id, readings: readings, viewport: viewport, anchor: top ? .top : .center)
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
                        let suggestions = playback.readings.suggestions(itemID: playback.itemID, lyrics: value)
                        let line = LyricWordText(active.text, showsReadings: true, suggestions: suggestions[active.id] ?? [])
                        LineText(lyric: line, range: nil, role: .current, timed: true, karaoke: false, selectable: false)
                            .frame(maxWidth: 520)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden().accessibilityHidden(true)
                            .background { CueMeasurement(id: active.id, readings: readings, size: $measuredCue) }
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
        var karaoke = false
        let action: () -> Void

        var body: some View {
            Button(action: action) {
                Label("Back to Now", systemImage: "arrow.down.to.line")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, karaoke ? 18 : 0)
                    .frame(maxWidth: karaoke ? nil : .infinity, minHeight: 44, alignment: .leading)
                    .background(karaoke ? Color(WharfColor.hex(0x31394D)) : .clear, in: Capsule())
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(karaoke ? .white : LyricsInk.action)
            .accessibilityHint("Shows the current line without changing playback.")
            .frame(maxWidth: .infinity, minHeight: karaoke ? 52 : 44, alignment: karaoke ? .center : .leading)
        }
    }

    private func lyricRows(active: LyricLine?, eager: Bool = false) -> some View {
        // Anchor an intro just above the words, *after* the centering space.
        let edgeSpace = value.isSynced ? max(topInset, (viewportSize.height - 44) / 2) : topInset
        return VStack(spacing: 0) {
            Color.clear.frame(height: topInset).id(Anchor.start).accessibilityHidden(true)
            Group {
                if eager {
                    // Use actual wrapped heights rather than offscreen estimates
                    // for typical songs. Long documents stay lazy.
                    VStack(alignment: .leading, spacing: 0) {
                        lyricContent(active: active)
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        lyricContent(active: active)
                    }
                }
            }
            .multilineTextAlignment(.leading)

            ZStack(alignment: .topLeading) {
                if sharesPlayerScroll && value.isSynced {
                    // The controls already provide room above the first cue.
                    Color.clear.containerRelativeFrame(.vertical) { height, _ in height / 2 }
                        .accessibilityHidden(true)
                }
                if karaoke == nil {
                    Text("Lyrics · \(value.source)").font(.caption)
                        .foregroundStyle(contrast == .increased ? WharfColor.mutedForeground : NowPlayingPalette.detail(colorScheme))
                        .padding(.leading, LineText.normalInset)
                        .padding(.vertical, 20)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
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
        let readings = playback.readings.visibleSelection
        let suggestions = playback.readings.suggestions(itemID: item, lyrics: value)
        let highlight = if let karaoke {
            karaoke.highlight
        } else {
            value.savedSync?.highlight(at: playback.lyricPosition)
        }
        let height = viewportSize.height
        let fadeEdges = value.isSynced && !sharesPlayerScroll && following && !userScrolling && !manualReveal
            && contrast != .increased && !dynamicTypeSize.isAccessibilitySize && height > 240
        ForEach(value.lines) { line in
            let role = emphasis(for: line, active: active)
            let next = karaoke?.next?.id == line.id
            let depth: CGFloat = fadeEdges && !role.active && !next ? min(height * 0.18, karaoke == nil ? 42 : 90) : 0
            let word = role == .synced && highlight?.sequence == line.id ? highlight?.word : nil
            Group {
                if line.text.isEmpty {
                    Color.clear.frame(height: 12).accessibilityHidden(true)
                } else {
                    lyricLine(line, role: role, word: word, next: next, item: item,
                              suggestions: suggestions[line.id] ?? [])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .visualEffect { content, geometry in
                let center = geometry.frame(in: .scrollView(axis: .vertical)).midY
                let distance = min(center, height - center)
                return content.opacity(depth > 0 ? min(1, max(0.16, Double(distance / depth))) : 1)
            }
            .background {
                if !sharesPlayerScroll && active?.id == line.id {
                    CueMeasurement(id: line.id, readings: readings, size: $measuredCue)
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
        withAnimation(animated ? .easeInOut(duration: 0.18) : nil) {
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
        let position = poster?.time ?? playback.lyricPosition
        if position < timing.start { return .future }
        if position >= timing.end { return .past }
        return .synced
    }

    private func seekTime(_ line: LyricLine) -> Double? {
        guard value.isSynced, let time = line.time, playback.seekable, playback.phase == .ready,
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

    @ViewBuilder private func lyricLine(_ line: LyricLine, role: Emphasis, word: SyncedLyricsStore.Word?,
                                        next: Bool, item: UUID, suggestions: [LyricWordText.Ruby]) -> some View {
        let lyric = LyricWordText(line.text, showsReadings: true, suggestions: suggestions)
        let range = lyric.validatedRange(word.map { NSRange(location: $0.location, length: $0.length) })
        let time = seekTime(line)
        let label = if karaoke != nil && role.active {
            Text("Now: \(lyric.accessibilityLabel)")
        } else if next {
            Text("Next line: \(lyric.accessibilityLabel)")
        } else {
            lyric.accessibilityLabel
        }
        lyricAction(line, item: item, lyric: lyric, label: label) {
            LineText(lyric: lyric, range: range, role: role, timed: value.isSynced,
                     karaoke: karaoke != nil, selectable: time == nil)
        }
    }

    @ViewBuilder private func lyricAction<Content: View>(_ line: LyricLine, item: UUID,
                                                         lyric: LyricWordText, label: Text,
                                                         panes: LyricMVPanes? = nil, duplicate: Bool = false,
                                                         @ViewBuilder ink: () -> Content) -> some View {
        let text = ink()
        let time = seekTime(line)
        if let time {
            Button {
                if playback.itemID == item { seek(to: time) }
            } label: {
                if let panes {
                    text.contentShape([.interaction, .contextMenuPreview], panes)
                } else {
                    text.contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityHint("Seeks to \(PlaybackSpeech.duration(time)).")
            .accessibilityHidden(covered || duplicate)
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") {
                    if playback.itemID == item { UIPasteboard.general.string = lyric.source }
                }
            }
        } else {
            text.accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityHidden(covered || duplicate)
                .accessibilityAction(named: Text("Copy")) {
                    if playback.itemID == item { UIPasteboard.general.string = lyric.source }
                }
        }
    }

    /// Both surfaces measure the original occurrence map with the same TextKit
    /// renderer, even for untimed lyrics. A changing word only changes its ink.
    private struct LineText: View {
        let lyric: LyricWordText
        let range: NSRange?
        let role: Emphasis
        let timed: Bool
        let karaoke: Bool
        let selectable: Bool
        @ScaledMetric(relativeTo: .title3) private var normalSize: CGFloat = 20
        @ScaledMetric(relativeTo: .title) private var karaokeSize: CGFloat = 31

        static let normalInset: CGFloat = 19 // 8 inset, 3 marker, 8 gap

        var body: some View {
            let size = karaoke ? karaokeSize : normalSize
            let accent = karaoke ? KaraokePalette.accent : LyricsInk.action
            let ink: Color = timed ? role.ink(karaoke: karaoke) : (karaoke ? .white : .primary)
            let neighbor: UIFont.Weight = karaoke ? .semibold : .regular
            let room = ceil(size * 0.52 + 2) // LyricRubyText's reading ascent
            let lineHeight = UIFont.systemFont(ofSize: size, weight: .bold).lineHeight
            HStack(alignment: .top, spacing: karaoke ? 13 : 8) {
                Capsule()
                    .fill(role.active ? accent : Color.clear)
                    .frame(width: karaoke ? 4 : 3, height: size)
                    .padding(.top, LyricRubyText.Reader.ruleSpace + room + (lineHeight - size) / 2)
                    .accessibilityHidden(true)
                ZStack(alignment: .topLeading) {
                    if timed {
                        // Reserve the taller of both wraps before the cue becomes
                        // current. Never expose the measuring layer as a lyric.
                        LyricRubyText(line: lyric, range: nil, ink: ink, weight: role.active ? neighbor : .bold,
                                      selectable: false, scaledFontSize: size, karaoke: karaoke)
                            .hidden().allowsHitTesting(false).accessibilityHidden(true)
                    }
                    LyricRubyText(line: lyric, range: range, ink: ink, weight: role.active ? .bold : neighbor,
                                  selectable: selectable, scaledFontSize: size, karaoke: karaoke)
                        .allowsHitTesting(selectable)
                        .accessibilityHidden(true)
                }
                // Center the base, not the combined ruby rectangle. Reserve the
                // same headroom for bare lines and keep the first-line marker still.
                .padding(.top, lyric.ruby.isEmpty ? room : 0)
                .padding(.bottom, room)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, karaoke ? 0 : 8)
            .frame(maxWidth: .infinity, minHeight: karaoke ? 98 : 60, alignment: .leading)
        }
    }
}
