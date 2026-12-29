import SwiftUI
import UIKit

extension EnvironmentValues {
    @Entry var sidewaysLyrics: Bool = false
    @Entry var documentManuallyScrolling: Bool = false
    @Entry var posterReaderColors: MVColors? = nil
}

enum LyricsInk {
    static let action = WharfColor.dynamic(light: 0x005AC1, dark: 0x78B5FF)
    static let singing = Color(WharfColor.dynamicUIColor(light: 0x005AC1, dark: 0x78B5FF,
                                                         increasedLight: 0x003D88, increasedDark: 0xA3D7FF))
    static let sung = Color(WharfColor.dynamicUIColor(light: 0x496687, dark: 0x94AFCE,
                                                      increasedLight: 0x364F70, increasedDark: 0xB4CCEA))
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
    let covered: Bool
    let openKaraoke: () -> Void
    @ObservedObject private var preferences = LyricsPreferences.shared
    @ObservedObject private var syncModel = LyricModelController.shared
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
                let showsTiming = value.savedSync != nil || lyrics.syncIssue == .read
                    || (lyrics.canSync && LyricModelController.shared.isAvailable)
                LyricsReader(value: value, sharesPlayerScroll: sharesPlayerScroll,
                             timing: showsTiming ? lyrics : nil,
                             modelBusy: value.savedSync == nil && (syncModel.checking || syncModel.busy),
                             covered: covered, openKaraoke: openKaraoke)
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
                if lyrics.syncIssue == .read {
                    status("Couldn’t Read Saved Lyrics", symbol: "exclamationmark.triangle",
                           detail: "Your saved lyrics haven’t been changed.")
                } else {
                    status("Lyrics unavailable", symbol: "exclamationmark.triangle", detail: "Wharf couldn’t load the lyrics.")
                }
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
        let covered: Bool

        var body: some View {
            if case .loaded(let value) = lyrics.state {
                LoadedLyricsPanel.DocumentTools(value: value, proxy: proxy, scrollPhase: scrollPhase,
                                                paneHeight: paneHeight, covered: covered)
            }
        }
    }
}

/// Standalone cached lyrics share this reader without lookup or timing controls.
struct LyricsReader: View {
    let value: TrackLyrics
    let sharesPlayerScroll: Bool
    var timing: LyricsCoordinator?
    var modelBusy = false
    let covered: Bool
    let openKaraoke: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.sidewaysLyrics) private var sideways
    @State private var karaokeWidth: CGFloat = 0
    @State private var actionWidth: CGFloat = 0
    @State private var syncWidth: CGFloat = 0

    private var karaokeTitle: some View {
        HStack(spacing: 6) {
            Image(systemName: "viewfinder").font(.body).accessibilityHidden(true)
            Text("Karaoke").font(.subheadline.weight(.semibold))
        }
        .fixedSize()
    }

    private var needsMessageRow: Bool {
        guard let timing else { return false }
        if timing.syncIssue != nil || modelBusy { return true }
        switch timing.syncPhase {
        case .idle, .saved(partial: false): return false
        default: return true
        }
    }

    var body: some View {
        let item = playback.itemID
        let stacked = needsMessageRow || (!sideways && typeSize.isAccessibilitySize)
        let symbols = sideways && typeSize.isAccessibilitySize
        // Keep the last 30 points for the options target even without readings.
        // Its other 14 points sit in the margin, lining up the dots with the divider.
        let spare = actionWidth - 30 - syncWidth - karaokeWidth
        let compact = !stacked && (symbols || (syncWidth > 0 && spare < 8))
        let gap: CGFloat = compact ? 8 : min(24, max(8, floor(spare)))
        let actions = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                              : AnyLayout(HStackLayout(spacing: gap))
        VStack(alignment: .leading, spacing: 0) {
            if value.hasKaraokeLyrics {
                actions {
                    if let timing {
                        // Keep a single menu, consent sheet and model task while fitting
                        // the actual selected timing title (including its chevron).
                        LyricSyncRow(lyrics: timing, value: value, iconOnly: compact)
                            .fixedSize(horizontal: !stacked, vertical: true)
                            .offset(x: compact || stacked ? 0 : -1)
                            .onGeometryChange(for: CGFloat.self) { geometry in
                                stacked || compact ? 0 : geometry.size.width
                            } action: { width in
                                if width > 0 { syncWidth = width }
                            }
                    }
                    HStack(spacing: 0) {
                        Button {
                            if item == playback.itemID { openKaraoke() }
                        } label: {
                            ViewThatFits(in: .horizontal) {
                                if !symbols { karaokeTitle }
                                Image(systemName: "viewfinder").font(.body)
                                    .frame(width: 44, height: 44).accessibilityHidden(true)
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Karaoke")
                        .accessibilityIdentifier("nowPlaying.lyrics.karaoke")
                        .accessibilityHint("Shows lyrics full screen without changing playback.")
                        Spacer(minLength: 0)
                        TrackReadingActions(readings: playback.readings)
                            .tint(LyricsInk.action)
                            .frame(width: 44, height: 44)
                            .padding(.trailing, -14)
                    }
                    .foregroundStyle(LyricsInk.action)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    // Measure the localized title even when only its icon fits.
                    karaokeTitle.hidden().accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { karaokeWidth = $0 }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { actionWidth = $0 }
                .onChange(of: typeSize) { if compact { syncWidth = 0 } }
                .onChange(of: value) { if compact { syncWidth = 0 } }
                TrackReadingStatus(readings: playback.readings)
                Divider()
            }
            // Only the remaining space is a viewport. In compact layouts both
            // the row and the lyrics belong to the existing player document.
            LoadedLyricsPanel(value: value.forReader, sharesPlayerScroll: sharesPlayerScroll, topInset: 8, covered: covered)
                .accessibilityHidden(covered)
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

    // The visible reader already has a boundary clock; don't create a second
    // display link for the shared document or publish the raw playhead.
    var documentWordSlot = 0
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
    var classicStage = false
    @State private var measures = SingingMeasure()
    @State private var posterPair = PosterPairMeasure()
    @Environment(\.posterPairViewport) private var posterViewport
    @Environment(\.posterReducedMotion) private var posterReducedMotion
    @Environment(\.posterSideBleed) private var posterBleed
    @ScaledMetric(relativeTo: .body) private var singingFloor: CGFloat = 18
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(LyricReadingPosition.self) private var reading: LyricReadingPosition?
    @Environment(KaraokeActivity.self) private var karaokeActivity: KaraokeActivity?
    @Environment(\.documentManuallyScrolling) private var documentManuallyScrolling
    @Environment(\.sidewaysLyrics) private var sideways
    @State private var following = true
    @State private var userScrolling = false
    @State private var viewportSize = CGSize.zero
    @ScaledMetric(relativeTo: .title2) private var upcomingSize: CGFloat = 23
    @State private var backHeight: CGFloat = 0
    @State private var measuredCue: CueSize?
    var tallCue = TallCue()
    @State private var lastFollowTarget: FollowTarget?
    @State private var wordIntervals: PosterIntervals?
    @State private var wordSlot = 0
    @State private var coveredTime: Double?
    @Environment(\.scenePhase) private var scenePhase

    private var manualReveal: Bool { voiceOver || UIAccessibility.isSwitchControlRunning }

    // The ordinary player's elapsed updates are too coarse for short words.
    // Reuse Karaoke's real media clock (frozen on a pending seek or pause).
    // The slot only requests a redraw; never infer progress from ticks.
    private func readerTime(at _: Int) -> Double {
        if let poster { return poster.time }
        if covered, let coveredTime { return coveredTime }
        return karaoke != nil || wordIntervals != nil ? playback.posterTime : playback.lyricPosition
    }

    @ViewBuilder private var wordClock: some View {
        // In full-screen Karaoke the enclosing cue owns the redraw clock.
        if karaoke == nil, value.isSynced, !covered {
            Color.clear.onChange(of: value, initial: true) { _, track in
                let timed = track.lines.indices.contains { track.timing(at: $0) != nil }
                wordIntervals = timed ? PosterIntervals(track) : nil
            }
            if let wordIntervals, scenePhase == .active, playback.posterRunning {
                TimelineView(.animation(minimumInterval: 1.0 / 60)) { _ in
                    let slot = wordIntervals.slot(at: playback.posterTime)
                    Color.clear.onChange(of: slot, initial: true) { _, now in
                        if wordSlot != now { wordSlot = now }
                        if sharesPlayerScroll, reading?.documentWordSlot != now { reading?.documentWordSlot = now }
                    }
                }
            }
        }
    }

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
        let tallHeight: CGFloat?

        func retained(for id: Int?, readings: UUID?, viewport: CGSize) -> UnitPoint {
            self.id == id && self.viewport == viewport && self.readings == readings ? anchor : .top
        }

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

        func ink(karaoke: Bool, poster: MVColors?) -> Color {
            switch self {
            case .past: poster?.sung.color ?? (karaoke ? KaraokePalette.past : LyricsInk.past)
            case .current, .synced: poster?.ink.color ?? (karaoke ? .white : .primary)
            case .future: poster?.muted.color ?? (karaoke ? KaraokePalette.next : LyricsInk.future)
            }
        }
    }

    /// A half-open aligned cue can end without an LRC gap marker. Keep its
    /// scroll anchor through the rest, including on seek or reopen. Emphasis
    /// below still checks the interval end, so this row is past, not selected.
    private static func viewportLine(in value: TrackLyrics, at position: Double) -> LyricLine? {
        let current = value.activeLine(at: position)
        guard current == nil, value.isSynced, position.isFinite else { return current }
        for index in value.lines.indices.reversed() {
            if let timing = value.timing(at: index), timing.end <= position { return value.lines[index] }
        }
        return nil // Intro, not a rest between cues.
    }

    var body: some View {
        let active = karaoke?.anchor ?? Self.viewportLine(in: value, at: readerTime(at: wordSlot))
        if sharesPlayerScroll {
            lyricRows(active: active)
        } else if let poster, let karaoke {
            GeometryReader { bounds in
                let seam = bounds.lyricDivision.flatMap { $0.height > $0.width ? $0 : nil }
                let panes = LyricMVPanes(width: bounds.size.width, division: seam, mirrored: layoutDirection == .rightToLeft)
                let width = max(1, (seam?.minX ?? bounds.size.width) - (seam != nil ? 12 : 0))
                let room = CGSize(width: panes?.width ?? width, height: bounds.size.height)
                let followingCue = following && !manualReveal && !userScrolling && !playback.lyricsAtEnd &&
                    (seam == nil || panes != nil)
                let paired = !classicStage && PosterIntervals.usesNewStage(poster.direction.theme)
                if followingCue, paired,
                   let page = posterPair.compose(poster, live: karaoke, track: value, size: room, panes: panes,
                                                 viewport: posterViewport, bleed: posterBleed, scale: singingFloor / 18) {
                    pairStage(poster, page: page, panes: panes)
                } else if followingCue, !paired, dynamicTypeSize <= .accessibility1,
                          let pair = measures.compose(poster.cue, theme: classicStage ? 0 : poster.direction.theme,
                                                      size: room, panes: panes, minimum: max(17, singingFloor)) {
                    posterStage(poster, cue: karaoke, pair: pair, panes: panes)
                } else {
                    posterReader(active: active, width: width)
                }
            }
        } else if value.isSynced {
            lyricsViewport(active: active)
        } else {
            ScrollViewReader { proxy in
                ScrollView { lyricRows(active: nil) }
                    .onAppear {
                        if !manualReveal, let anchor = reading?.anchor(for: playback.itemID) {
                            proxy.scrollTo(anchor, anchor: .top)
                        }
                    }
                    .onScrollPhaseChange { _, phase in
                        userScrolling = phase == .interacting || phase == .decelerating
                    }
            }
        }
    }

    private func posterReader(active: LyricLine?, width: CGFloat) -> some View {
        // Browsing, VoiceOver and an oversized line all use this same reader.
        // Classic also carries a frame, but keeps its original navy card.
        let colors = classicStage ? nil : poster?.inks.colors
        return lyricsViewport(active: active)
            .frame(width: width)
            .background(colors?.ground.color ?? KaraokePalette.base, in: RoundedRectangle(cornerRadius: 16))
            .environment(\.posterReaderColors, colors)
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

    private func pairStage(_ frame: PosterFrame, page: PosterPairPage, panes: LyricMVPanes?) -> some View {
        let item = playback.itemID
        let quiet = frame.cue.isQuiet
        let changing = frame.exit != nil && !posterReducedMotion
        let pending = page.next.map { next in
            PosterPairMeasure.Preparation(
                canvas: .init(theme: frame.direction.theme, size: page.layout.size, viewport: posterViewport,
                              bleed: posterBleed, scale: singingFloor / 18, panes: panes),
                next: next.id, track: value, readings: frame.suggestions)
        }
        return ZStack(alignment: .topLeading) {
            PosterPairView(frame: frame, page: page, track: value)
                .task(id: pending, priority: .utility) {
                    if let pending { await posterPair.prepare(pending) }
                }
            if let line = page.current, let lyric = frame.cue.current, let target = page.layout.firstTarget {
                let label = if !quiet {
                    Text("Now: \(lyric.accessibilityLabel)")
                } else if (line.time ?? 0) > frame.time {
                    Text("Next line: \(lyric.accessibilityLabel)")
                } else {
                    lyric.accessibilityLabel
                }
                let hit = changing && panes == nil ? CGRect(origin: .zero, size: page.layout.size) : target
                lyricAction(line, item: item, lyric: lyric, label: label) {
                    Color.clear.frame(width: hit.width, height: hit.height)
                }
                .accessibilityAddTraits(quiet ? [] : .isSelected)
                .position(x: hit.midX, y: hit.midY)
            }
            if !changing, let line = page.next, let lyric = frame.cue.next, let target = page.layout.nextTarget {
                lyricAction(line, item: item, lyric: lyric, label: Text("Next line: \(lyric.accessibilityLabel)")) {
                    Color.clear.frame(width: target.width, height: target.height)
                }
                .position(x: target.midX, y: target.midY)
            }
        }
        .frame(width: page.layout.size.width, height: page.layout.size.height)
        .contentShape(panes.map { AnyShape($0) } ?? AnyShape(Rectangle()))
        .environment(\.layoutDirection, .leftToRight)
        .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { event in
            guard abs(event.translation.height) > abs(event.translation.width) else { return }
            lastFollowTarget = nil
            following = false
        })
        .transaction { $0.animation = nil }
    }

    // One visible row, one original tap target. Manual browsing stays mounted
    // across treatments, including the moment the playhead crosses a line.
    private func posterStage(_ frame: PosterFrame, cue: KaraokeCue, pair: SingingMeasure.Pair,
                             panes: LyricMVPanes?) -> some View {
        let item = playback.itemID
        let arrival = WordArrival(track: value, current: cue.current, next: cue.next, text: frame.cue.next, layout: pair.next)
        return VStack(spacing: 0) {
            if let line = cue.current, let lyric = frame.cue.current, let layout = pair.current {
                lyricAction(line, item: item, lyric: lyric, label: Text("Now: \(lyric.accessibilityLabel)"), panes: panes) {
                    SingingRow(line: layout, frame: frame, panes: panes, next: false, classic: classicStage, arrival: nil, track: value)
                        .frame(width: pair.row.width, height: pair.row.height)
                }
                .accessibilityAddTraits(.isSelected)
            }
            if let line = cue.next, let lyric = frame.cue.next, let layout = pair.next {
                lyricAction(line, item: item, lyric: lyric, label: Text("Next line: \(lyric.accessibilityLabel)"), panes: panes) {
                    SingingRow(line: layout, frame: frame, panes: panes, next: true, classic: classicStage, arrival: arrival, track: value)
                        .frame(width: pair.row.width, height: pair.row.height)
                }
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

    // ScrollViewReader aligns the same fractional point in both rectangles.
    // Place the current row's centre one third down, or show its beginning
    // if that would cut off the first words at large text sizes.
    static func readerAnchor(height: CGFloat?, viewport: CGFloat) -> UnitPoint {
        guard let height, height > 0, viewport > height else { return .top }
        let top = max(0, viewport / 3 - height / 2)
        return UnitPoint(x: 0.5, y: top / (viewport - height))
    }

    // ScrollViewReader aligns the same fraction of the cue and the viewport.
    // For an oversized cue keep the current window until the sung fragment
    // would leave it. A word boundary or rest alone is not a scroll request.
    static func wordAnchor(height: CGFloat, viewport: CGFloat, word: CGRect?, previous: UnitPoint,
                           obscured: CGFloat = 0) -> UnitPoint {
        guard viewport > 0, height > viewport else { return readerAnchor(height: height, viewport: viewport) }
        guard let word else { return previous }
        let travel = height - viewport
        let offset = travel * previous.y
        // Keep the row clear of the sideways bottom fade. The scroll view
        // can also reserve that edge as a content margin when aligning it.
        let visible = max(0, viewport - obscured)
        if word.minY >= offset + previous.y * obscured, word.maxY <= offset + visible { return previous }
        let top = max(0, min(visible - word.height, max(obscured, visible / 3 - word.height / 2)))
        return UnitPoint(x: 0.5, y: min(1, max(0, (word.minY - top) / travel)))
    }

    @MainActor struct TallCue: DynamicProperty {
        @Environment(\.dynamicTypeSize) private var typeSize
        @Environment(\.displayScale) private var scale
        @EnvironmentObject private var playback: PlaybackController
        @ScaledMetric(relativeTo: .title3) private var size: CGFloat = 20
        @State private var layout = LyricRubyText.WordLayout()

        func anchor(for active: LyricLine?, in value: TrackLyrics, at time: Double, height: CGFloat?,
                    viewport: CGSize, previous: UnitPoint, obscured: CGFloat = 0) -> UnitPoint {
            let normal = LoadedLyricsPanel.readerAnchor(height: height, viewport: viewport.height)
            guard typeSize.isAccessibilitySize, viewport.height > 0, let active,
                  height.map({ $0 > viewport.height }) ?? true,
                  let index = value.lines.firstIndex(of: active), let timing = value.timing(at: index),
                  !timing.words.isEmpty else { return normal }
            let word = playback.lyricsAtEnd ? nil : WordMarks(timing, at: time).singing
            guard let word else { return previous }
            let suggestions = playback.readings.suggestions(itemID: playback.itemID, lyrics: value)
            let line = LyricWordText(active.text, showsReadings: true, suggestions: suggestions[active.id] ?? [])
            guard let fragment = layout.fragment(word, in: line, words: timing.words,
                                                 width: min(520, viewport.width), size: size, scale: scale)
            else { return previous }
            let room = LineText.readingRoom(size)
            let top = line.ruby.isEmpty ? room : 0
            return LoadedLyricsPanel.wordAnchor(height: height ?? fragment.height + top + room, viewport: viewport.height,
                                                word: fragment.rect.offsetBy(dx: 0, dy: top), previous: previous, obscured: obscured)
        }
    }

    // Classify the reader's actual row, not just the painted page: its scroll
    // anchor can already be the next line during a rest. Keep burst rows in
    // the same ink before, during and after their cue.
    static func steadyPosterReader(_ poster: PosterFrame?, lineID: Int?, classic: Bool, reduced: Bool) -> Bool {
        guard let poster, !classic else { return false }
        return reduced || (poster.intervals?.still(lineID: lineID, rate: poster.rate) ?? poster.dense)
    }

    private func lyricsViewport(active: LyricLine?) -> some View {
        let reduced = reduceMotion || (!classicStage && poster?.dense == true) ||
            Self.steadyPosterReader(poster, lineID: active?.id, classic: classicStage, reduced: posterReducedMotion)
        let eager = Self.canMeasureEagerly(value.lines)
        let readings = playback.readings.visibleSelection
        let cueHeight = measuredCue?.id == active?.id && measuredCue?.readings == readings ? measuredCue?.height : nil
        let visibleHeight = viewportSize.height - (manualReveal ? backHeight : 0)
        let isLaidOut = viewportSize.height > 0 && (!eager || active == nil || cueHeight != nil)
        let anchor: UnitPoint
        if karaoke != nil {
            let alignTop = visibleHeight < 250 || (cueHeight.map { $0 > visibleHeight * 0.55 } ?? dynamicTypeSize.isAccessibilitySize)
            anchor = alignTop ? .top : UnitPoint(x: 0.5, y: 0.43)
        } else if isLaidOut || manualReveal {
            let viewport = CGSize(width: viewportSize.width, height: visibleHeight)
            let previous = lastFollowTarget?.retained(for: active?.id, readings: readings, viewport: viewportSize) ?? .top
            let base = tallCue.anchor(for: active, in: value, at: readerTime(at: wordSlot), height: cueHeight,
                                      viewport: viewport, previous: previous, obscured: sideways && !manualReveal ? 44 : 0)
            // Give the previous line’s readings a clear margin at the divider.
            // Adjust the follow point only; never inset the scroll view or the tools.
            if sideways, !manualReveal, !dynamicTypeSize.isAccessibilitySize,
               let cueHeight, visibleHeight >= cueHeight * 2 + 88 {
                let travel = visibleHeight - cueHeight
                anchor = UnitPoint(x: base.x, y: min(0.5, base.y + 12 / travel))
            } else {
                anchor = base
            }
        } else {
            anchor = .top
        }
        // Width can change before the rewrapped height arrives. Realign
        // once on the final geometry even if its fractional anchor is equal.
        let tallHeight = karaoke == nil && dynamicTypeSize.isAccessibilitySize && (cueHeight ?? 0) > visibleHeight ? cueHeight : nil
        let target = FollowTarget(id: active?.id, readings: readings, viewport: viewportSize, anchor: anchor,
                                  tallHeight: tallHeight)
        // During a seek the scrubber may already show the proposed position;
        // wait for the player’s lyric clock before moving to the new row.
        let seeking = !playback.posterCanSample
        // Opening Karaoke is an explicit reveal. Do it once with VoiceOver or
        // Switch Control, then keep the reader still until Back to Now.
        let reveal = !manualReveal || (karaoke != nil && lastFollowTarget == nil)
        let requested = !covered && isLaidOut && following && reading?.anchor(for: playback.itemID) == nil && !seeking && !userScrolling && reveal ? target : nil
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView {
                    lyricRows(active: active, eager: eager)
                        .padding(.leading, karaoke == nil ? 11 : 0)
                }
                    .padding(.leading, karaoke == nil ? -11 : 0)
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
                        Self.scroll(proxy, to: request.id, anchor: request.anchor, animated: animate && !reduced)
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
                    BackToNow(value: value, karaokeCue: karaoke) {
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
            .preference(key: KaraokeReaderActive.self, value: karaoke != nil && (!following || userScrolling || manualReveal))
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
        let covered: Bool
        @EnvironmentObject private var playback: PlaybackController
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
        @Environment(\.dynamicTypeSize) private var typeSize
        @Environment(LyricReadingPosition.self) private var reading: LyricReadingPosition?
        @State private var following = false
        @State private var backSize = CGSize.zero
        @State private var measuredCue: CueSize?
        var tallCue = TallCue()
        @State private var lastFollowTarget: FollowTarget?
        private var manualReveal: Bool { voiceOver || UIAccessibility.isSwitchControlRunning }

        var body: some View {
            if value.isSynced {
                let _ = reading?.documentWordSlot
                let active = LoadedLyricsPanel.viewportLine(in: value, at: playback.posterTime)
                let viewport = CGSize(width: backSize.width, height: max(0, paneHeight - backSize.height))
                let readings = playback.readings.visibleSelection
                let height = measuredCue?.id == active?.id && measuredCue?.readings == readings ? measuredCue?.height : nil
                let previous = lastFollowTarget?.retained(for: active?.id, readings: readings, viewport: viewport) ?? .top
                let anchor = tallCue.anchor(for: active, in: value, at: playback.posterTime, height: height,
                                           viewport: viewport, previous: previous)
                let tallHeight = typeSize.isAccessibilitySize && (height ?? 0) > viewport.height ? height : nil
                let target = FollowTarget(id: active?.id, readings: readings, viewport: viewport, anchor: anchor,
                                          tallHeight: tallHeight)
                let ready = active == nil || active?.text.isEmpty == true || height != nil
                let seeking = playback.elapsed != playback.lyricPosition
                let canMove = scrollPhase == .idle || scrollPhase == .animating
                let requested = !covered && ready && canMove && following && !manualReveal && !seeking ? target : nil
                BackToNow(value: value) {
                    reading?.follow()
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
                        let timing = value.lines.firstIndex(of: active).flatMap { value.timing(at: $0) }
                        LineText(lyric: line, marks: WordMarks(), wrapWords: timing?.words ?? [],
                                 role: .current, timed: true, karaoke: false, selectable: false)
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

    static func returnAnnouncement(for cue: KaraokeCue, suggestions: TrackReadingPass.Results) -> String {
        guard let line = cue.current ?? cue.next else { return String(localized: "End of lyrics.") }
        let words = LyricWordText(line.text, showsReadings: true, suggestions: suggestions[line.id] ?? []).spoken
        return cue.current == nil ? String(localized: "Next line: \(words)") : String(localized: "Now: \(words)")
    }

    private struct BackToNow: View {
        let value: TrackLyrics
        var karaokeCue: KaraokeCue?
        let action: () -> Void
        @Environment(\.posterReaderColors) private var posterColors
        @EnvironmentObject private var playback: PlaybackController
        @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

        var body: some View {
            let karaoke = karaokeCue != nil
            let colors = karaoke ? posterColors : nil
            let item = playback.itemID
            Button {
                guard item == playback.itemID else { return }
                action()
                // Speak only on explicit return, not on every cue or layout change.
                guard voiceOver || UIAccessibility.isSwitchControlRunning else { return }
                let cue = karaokeCue ?? KaraokeCue(value, at: playback.posterTime, ended: playback.lyricsAtEnd)
                let suggestions = playback.readings.suggestions(itemID: item, lyrics: value)
                AccessibilityNotification.Announcement(LoadedLyricsPanel.returnAnnouncement(for: cue, suggestions: suggestions)).post()
            } label: {
                Label("Back to Now", systemImage: "arrow.down.to.line")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, karaoke ? 18 : 0)
                    .frame(maxWidth: karaoke ? nil : .infinity, minHeight: 44, alignment: .leading)
                    .background(colors?.t2.color ?? (karaoke ? Color(WharfColor.hex(0x31394D)) : .clear), in: Capsule())
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(colors?.ink.color ?? (karaoke ? .white : LyricsInk.action))
            .accessibilityHint("Shows the current line without changing playback.")
            .frame(maxWidth: .infinity, minHeight: karaoke ? 52 : 44, alignment: karaoke ? .center : .leading)
        }
    }

    private func lyricRows(active: LyricLine?, eager: Bool = false) -> some View {
        // Anchor an intro just above the words, *after* the centering space.
        let edgeSpace = value.isSynced ? max(topInset, (viewportSize.height - 44) / 2) : topInset
        // The final cue needs enough scrollable space below it to reach the
        // same anchor as every other cue, including in the shared document.
        let tail = value.isSynced && karaoke == nil ? max(topInset, viewportSize.height * 2 / 3) : edgeSpace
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
                    Color.clear.containerRelativeFrame(.vertical) { height, _ in height * 2 / 3 }
                        .accessibilityHidden(true)
                }
                if karaoke == nil {
                    Text("Lyrics · \(value.source)").font(.caption)
                        .foregroundStyle(contrast == .increased ? WharfColor.mutedForeground : NowPlayingPalette.detail(colorScheme))
                        .padding(.vertical, 20)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: karaoke == nil ? tail : edgeSpace * 1.5, alignment: .topLeading)
        }
        // Even a one-line song can start at the top before its first cue.
        .frame(minHeight: viewportSize.height, alignment: .top)
        .padding(.top, edgeSpace - topInset)
        .background { wordClock.allowsHitTesting(false).accessibilityHidden(true) }
        .onChange(of: covered, initial: true) { _, covered in
            // Freeze only this offscreen reader, not playback or its clock.
            // On return, readerTime immediately samples the current position.
            coveredTime = covered ? playback.posterTime : nil
        }
    }

    @ViewBuilder
    private func lyricContent(active: LyricLine?) -> some View {
        // The playback clock chooses the word. The scroll target stays a line,
        // even when the current line contains a rest between verified words.
        let item = playback.itemID
        let readings = playback.readings.visibleSelection
        let suggestions = playback.readings.suggestions(itemID: item, lyrics: value)
        let position = readerTime(at: wordSlot)
        let height = viewportSize.height
        // Poster inks are proofed at full opacity, including past and future lines.
        let fadeEdges = (poster == nil || classicStage) && value.isSynced && !sharesPlayerScroll
            && following && !userScrolling && !manualReveal && contrast != .increased
            && !dynamicTypeSize.isAccessibilitySize && height > 240
        // The scroll edge may soften distant rows, but never the upcoming words.
        let nextReaderLine = karaoke == nil && fadeEdges ? value.lines.drop(while: { line in
            guard let time = line.time else { return true }
            return time <= (active?.time ?? -.infinity)
        }).first { $0.time != nil && !$0.text.isEmpty }?.id : nil
        // Wrap every row from its own complete occurrence map, including
        // before it becomes current. Only the ink follows the playhead.
        ForEach(value.lines.enumerated(), id: \.element.id) { index, line in
            let timing = value.timing(at: index)
            let role = emphasis(for: line, active: active, timing: timing, at: position)
            let steady = following && !manualReveal && !userScrolling &&
                Self.steadyPosterReader(poster, lineID: line.id, classic: classicStage, reduced: posterReducedMotion)
            let marks = WordMarks(role == .synced ? timing : nil, at: position, steady: steady)
            let next = karaoke?.next?.id == line.id
            let floor: Double = sideways ? 0 : 0.16
            let depth: CGFloat = fadeEdges && !role.active && !next && nextReaderLine != line.id ? min(height * 0.18, karaoke == nil ? 42 : 90) : 0
            Group {
                if line.text.isEmpty {
                    Color.clear.frame(height: 12).accessibilityHidden(true)
                } else {
                    lyricLine(line, role: role, marks: marks, wrapWords: karaoke == nil ? timing?.words ?? [] : [],
                              next: next, item: item, suggestions: suggestions[line.id] ?? [])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .visualEffect { content, geometry in
                let center = geometry.frame(in: .scrollView(axis: .vertical)).midY
                let distance = min(center, height - center)
                return content.opacity(depth > 0 ? min(1, max(floor, Double(distance / depth))) : 1)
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
                if atTop, sharesPlayerScroll ? documentManuallyScrolling : userScrolling && (!following || !value.isSynced) {
                    reading?.remember(line.id, for: item)
                }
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

    /// Rebuild from the selected, half-open intervals even on a backwards
    /// seek. A gap can have completed words but never a live cue. These are
    /// source coordinates; LyricRubyText validates each against visible ruby.
    struct WordMarks: Equatable {
        private(set) var singing: NSRange?
        private(set) var sung: [NSRange] = []

        private(set) var steady = false
        private(set) var wordOnly = false

        init() {}

        init(_ timing: SyncedLyricsStore.LineTiming?, at position: Double, steady: Bool = false) {
            self.steady = steady
            // A rest inside a word-timed line is not a line-only cue.
            wordOnly = steady && timing?.words.isEmpty == false
            guard let timing, position.isFinite, timing.start <= position, position < timing.end else { return }
            for word in timing.words {
                guard word.start <= position else { break }
                let range = NSRange(location: word.location, length: word.length)
                if position < word.end {
                    singing = range
                    break
                }
                if !steady { sung.append(range) }
            }
        }
    }

    private func emphasis(for line: LyricLine, active: LyricLine?, timing: SyncedLyricsStore.LineTiming?,
                          at position: Double) -> Emphasis {
        guard value.isSynced, let start = line.time else { return .future }
        if playback.lyricsAtEnd { return .past }
        if let karaoke, line.id != karaoke.current?.id {
            return (line.time ?? .infinity) <= position ? .past : .future
        }
        guard let active else { return .future }
        guard line.id == active.id, !line.text.isEmpty else {
            return start <= (active.time ?? -.infinity) ? .past : .future
        }
        guard let timing else { return .current }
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

    @ViewBuilder private func lyricLine(_ line: LyricLine, role: Emphasis, marks: WordMarks,
                                        wrapWords: [SyncedLyricsStore.Word], next: Bool, item: UUID,
                                        suggestions: [LyricWordText.Ruby]) -> some View {
        let lyric = LyricWordText(line.text, showsReadings: true, suggestions: suggestions)
        let time = seekTime(line)
        let label = if karaoke != nil && role.active {
            Text("Now: \(lyric.accessibilityLabel)")
        } else if next {
            Text("Next line: \(lyric.accessibilityLabel)")
        } else {
            lyric.accessibilityLabel
        }
        lyricAction(line, item: item, lyric: lyric, label: label) {
            LineText(lyric: lyric, marks: marks, wrapWords: wrapWords, role: role, timed: value.isSynced,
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
                .onAppear { karaokeActivity?.menuOpen = true }
                .onDisappear { karaokeActivity?.menuOpen = false }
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
        let marks: WordMarks
        let wrapWords: [SyncedLyricsStore.Word]
        let role: Emphasis
        let timed: Bool
        let karaoke: Bool
        let selectable: Bool
        @Environment(\.posterReaderColors) private var posterColors
        @ScaledMetric(relativeTo: .title3) private var normalSize: CGFloat = 20
        @ScaledMetric(relativeTo: .title) private var karaokeSize: CGFloat = 31

        static func readingRoom(_ size: CGFloat) -> CGFloat { ceil(size * 0.52 + 2) }

        var body: some View {
            let size = karaoke ? karaokeSize : normalSize
            let colors = karaoke ? posterColors : nil
            let accent = colors?.sig.color ?? (karaoke ? KaraokePalette.accent : LyricsInk.singing)
            let ink = (marks.steady ? .current : (timed ? role : .current)).ink(karaoke: karaoke, poster: colors)
            let weight: UIFont.Weight = karaoke ? .medium : .regular
            let room = Self.readingRoom(size) // LyricRubyText's reading ascent
            let lineHeight = UIFont.systemFont(ofSize: size, weight: weight).lineHeight
            HStack(alignment: .top, spacing: karaoke ? 13 : 8) {
                Capsule()
                    .fill(role.active && !marks.wordOnly ? accent : Color.clear)
                    .frame(width: karaoke ? 4 : 3, height: size)
                    .padding(.top, LyricRubyText.Reader.ruleSpace + room + (lineHeight - size) / 2)
                    .accessibilityHidden(true)
                // One layout at one weight across waiting, live and past.
                // Only the ink and rules change, never the font metrics.
                LyricRubyText(line: lyric, range: marks.singing, ink: ink, weight: weight,
                              selectable: selectable, scaledFontSize: size, karaoke: karaoke, sung: marks.sung,
                              wrapWords: wrapWords, ruleOnly: marks.wordOnly)
                    .allowsHitTesting(selectable)
                    .accessibilityHidden(true)
                    // Center the base, not the combined ruby rectangle. Reserve the
                    // same headroom for bare lines and keep the first-line marker still.
                    .padding(.top, lyric.ruby.isEmpty ? room : 0)
                    .padding(.bottom, room)
            }
            .fixedSize(horizontal: false, vertical: true)
            // Hang the 3 pt marker and its 8 pt gap in the existing page margin.
            .padding(.leading, karaoke ? 0 : -11)
            .frame(maxWidth: .infinity, minHeight: karaoke ? 98 : 60, alignment: .leading)
        }
    }
}
