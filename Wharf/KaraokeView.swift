import AVFoundation
import SwiftUI
import UIKit

enum KaraokePalette {
    static let base = MVColors.navy.color
    static let past = Color(WharfColor.hex(0xBDC2D9))
    static let next = Color(WharfColor.hex(0xE3E8FA))
    static let accent = Color(WharfColor.hex(0xA3D7FF))
}

/// Keep interaction state local to this presentation. The Lyrics pane may still
/// be mounted underneath, and has its own scrubber and reading position.
@MainActor @Observable final class KaraokeActivity {
    var reading = false
    var menuOpen = false
    var tracking: UUID?

    func allowsRest(for item: UUID) -> Bool {
        !reading && !menuOpen && tracking != item
    }
}

struct KaraokeReaderActive: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue() || value
    }
}

/// A failed switch leaves the saved selection untouched. Retry only the
/// opposite selection, and only on the item and document that failed.
struct KaraokeTimingRetry {
    let item: UUID
    let words: TrackLyrics
    let enabled: Bool

    init?(item: UUID, content: KaraokeContent, offline: Bool, issue: LyricsCoordinator.SyncIssue?) {
        guard !offline, issue == .change, case .ready(let words) = content, let saved = words.savedSync else { return nil }
        self.item = item
        self.words = words
        enabled = !saved.useSyncedTiming
    }

    func matches(item: UUID, state: LyricsLoadState) -> Bool {
        self.item == item && state == .loaded(words)
    }
}

enum KaraokeHeaderIcon: String, View {
    case style = "paintpalette"
    case options = "ellipsis"
    case close = "xmark"

    var body: some View {
        Image(systemName: rawValue)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: self == .style ? 19 : 15, weight: .medium))
            .frame(width: 44, height: 44)
            .background(.foreground.opacity(0.13), in: Circle())
            .contentShape(Rectangle())
    }
}

/// The trailing controls always take their intrinsic width. Only the leading
/// metadata adapts, losing the optional cover before shortening either line.
struct KaraokeHeaderTitle: View {
    let title: String
    let artist: String?
    let artwork: UIImage?
    let compact: Bool
    let muted: Color
    var accessibilityPoster = false
    @ScaledMetric(relativeTo: .callout) var titleSize: CGFloat = 16
    @ScaledMetric(relativeTo: .subheadline) var artistSize: CGFloat = 14

    var body: some View {
        let metadata = VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).font(accessibilityPoster
                ? .system(size: min(28, titleSize), weight: .semibold) : .callout.weight(.semibold))
            if let artist, !artist.isEmpty {
                Text(verbatim: artist).font(.system(size: accessibilityPoster ? min(20, artistSize) : artistSize)).foregroundStyle(muted)
            }
        }
        .lineLimit(1)
        .truncationMode(.tail)
        ViewThatFits(in: .horizontal) {
            if let artwork, !accessibilityPoster {
                HStack(spacing: 10) {
                    MusicSleeve(image: artwork, side: compact ? 44 : 46, radius: 8)
                    metadata.fixedSize()
                }
            }
            metadata
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

/// A second presentation of Now Playing, not a new player or lyric session.
struct KaraokeView: View {
    @ObservedObject var lyrics: LyricsCoordinator
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Binding var poster: Bool
    @Environment(\.posterReducedMotion) private var reducedMotion

    private var content: KaraokeContent {
        guard !playback.hasVideo, !playback.isPlayingEmail else { return .unavailable }
        return KaraokeContent(status: playback.nowPlayingStatus, offline: playback.isOfflinePlayback,
                              cached: playback.offlineLyrics, lyrics: lyrics.state)
    }

    // Retain only the last ground through a skip. An unseen track may choose
    // its own palette; a presented one must never flash to a new base.
    @State private var visiblePalette: LyricMVPalette?
    @State private var activity = KaraokeActivity()
    @State private var screening = false
    @AccessibilityFocusState private var optionsFocused: Bool
    @State private var resting = false
    @State private var hoveringStyle = false
    @State private var lastContact = 0
    @GestureState private var touching = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase

    struct ScoreKey: Equatable {
        let item: UUID
        // Equal line text and line starts can still have new inline word times.
        let track: TrackLyrics

        // body can run before the initial onChange or a replacement document's
        // onChange. In either case the first word needs this exact burst map.
        static func intervals(for source: Self?, cachedFor compiled: Self?, cached: PosterIntervals) -> PosterIntervals {
            source == compiled ? cached : PosterIntervals(source?.track)
        }
    }
    @State private var compiled: ScoreKey?
    @State private var score: LyricMVScore?
    @State private var intervals = PosterIntervals()
    @State private var marker = 0
    private struct Style: Equatable {
        let item: UUID
        let theme: Int
    }
    @State private var presented: Style?
    private var requested: Style? {
        poster ? Style(item: playback.itemID, theme: playback.posterTheme) : nil
    }
    private var displayedTheme: Int {
        guard poster, let presented, presented.item == playback.itemID else { return playback.posterTheme }
        return presented.theme
    }

    private func sample(at _: Int) -> Double { playback.posterTime }

    private func boundary(at time: Double) -> Int {
        let theme = displayedTheme
        if poster && PosterIntervals.usesNewStage(theme) {
            return intervals.marker(at: time, theme: theme, reduced: reducedMotion, rate: Double(playback.rate))
        }
        return intervals.slot(at: time)
    }

    // This task belongs to the presented track, not to a single theme or
    // highlight. Coalesce wakes and always re-read current AV time on the
    // main actor: a callback in flight during a seek cannot select an old cue.
    private func observeEdges(_ key: ScoreKey) async {
        let player = playback.player
        let edges = intervals.playerBoundaries
        guard !edges.isEmpty else { return }
        let (wakes, sender) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = player.addBoundaryTimeObserver(forTimes: edges, queue: .main) { sender.yield(()) }
        defer { player.removeTimeObserver(token); sender.finish() }
        for await _ in wakes {
            guard !Task.isCancelled, compiled == key, playback.itemID == key.item else { break }
            guard playback.posterRunning else { continue }
            let now = boundary(at: playback.posterTime)
            if marker != now { marker = now }
        }
    }

    @ViewBuilder private var boundaries: some View {
        if !screening && score != nil && scenePhase == .active && playback.posterRunning {
            TimelineView(.animation) { _ in
                let slot = boundary(at: playback.posterTime)
                Color.clear.onChange(of: slot, initial: true) { _, value in
                    if marker != value { marker = value }
                }
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func reveal() {
        resting = false
        lastContact &+= 1
    }

    private var synced: TrackLyrics? {
        guard case .ready(let track) = content else { return nil }
        return track.isSynced ? track : nil
    }

    var body: some View {
        let state = content
        let retry = KaraokeTimingRetry(item: playback.itemID, content: state, offline: playback.isOfflinePlayback,
                                      issue: lyrics.syncIssue)
        let idle = activity.allowsRest(for: playback.itemID) && lyrics.syncPhase != .changing && retry == nil
        let item = playback.itemID
        let entry = playback.preparedPosterCover
        let incoming = entry?.palette ?? .fallback
        let palette = playback.posterPalette ?? visiblePalette.map { incoming.retainingGround(of: $0) } ?? incoming
        let picture = playback.posterPalette == nil ? entry?.picture : playback.posterPicture
        let track = synced
        let time = track != nil ? sample(at: marker) : playback.lyricPosition
        let theme = displayedTheme
        // The first render of a replacement document precedes onChange. Never
        // project a held page from the previous item or timing into that render.
        let source = track.map { value in
            ScoreKey(item: playback.itemID, track: value)
        }
        let clock = ScoreKey.intervals(for: source, cachedFor: compiled, cached: intervals)
        let score = source == compiled ? self.score : nil
        // Only the picture anticipates the next sung line. Derive the whole
        // page from media time on every boundary, including a paused seek.
        let projected = poster && score != nil && PosterIntervals.usesNewStage(theme)
            ? clock.projection(at: time, theme: theme, reduced: reducedMotion, ended: playback.lyricsAtEnd, rate: Double(playback.rate))
            : PosterIntervals.Projection()
        let pageStart = projected.quiet?.current.time ?? time
        let direction = (score?.direction(at: pageStart) ?? LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false))
            .themed(theme, beat: score?.beat(at: pageStart))
        let inks = LyricMVInks(palette: palette, highContrast: contrast == .increased,
                               distinguish: differentiate, theme: theme)
        let outgoing: PosterExit? = projected.change.flatMap { change in
            guard !reducedMotion, let score else { return nil }
            let t = change.previous.current.time ?? change.previousTime
            let prior = score.direction(at: t).themed(theme, beat: score.beat(at: t))
            return PosterExit(change: change, direction: prior, inks: inks)
        }
        return GeometryReader { bounds in
            let compact = bounds.size.height < 480
            let split = bounds.lyricDivision
            let vertical = split.map { $0.height > $0.width } == true
            let tabletop = split != nil && !vertical
            let wide = poster && bounds.size.width > bounds.size.height * 1.2
            let inline = (compact || wide) && bounds.size.width >= 520 && !vertical && !tabletop
            // The old upright inset is spare room. Give it back to the words
            // as the title and clocks grow; preserve Classic and standard size.
            let upright = split == nil && bounds.size.width < 520 && bounds.size.width <= bounds.size.height
            let lift: CGFloat = switch typeSize {
            case .xLarge: 6
            case .xxLarge: 12
            case .xxxLarge: 18
            case .accessibility1: 28
            case .accessibility2: 38
            default: typeSize.isAccessibilitySize ? 55 : 0
            }
            // Placement adds 9 pt and the band adds 4: leave at least 16 pt.
            let bottom = upright && track != nil ? 58 - (poster ? lift : 0) : 0
            let mayRest = poster && compact && inline && split == nil && playback.posterRunning &&
                !voiceOver && !UIAccessibility.isSwitchControlRunning && scenePhase == .active && !touching && idle
            let hidden = mayRest && resting
            let controls = inline ? AnyLayout(HStackLayout(spacing: 24)) : AnyLayout(VStackLayout(spacing: 12))
            let margin: CGFloat = bounds.size.width < 350 ? 16 : 24
            let sides = margin + max(bounds.safeAreaInsets.leading, bounds.safeAreaInsets.trailing)
            LyricMVPlacement(split: split, resting: hidden, inset: margin,
                             short: compact || tabletop, poster: poster) {
                if hidden {
                    Color.clear.frame(height: 0).accessibilityHidden(true).allowsHitTesting(false)
                } else {
                    VStack(spacing: 0) {
                        header(state, compact: compact, inks: inks)
                        if case .ready = state, !compact, !tabletop, !typeSize.isAccessibilitySize {
                            TrackReadingStatus(readings: playback.readings)
                        }
                    }
                    .foregroundStyle(poster ? inks.ink.color : .white)
                    .tint(poster ? inks.ink.color : .white)
                }
                ZStack {
                    switch state {
                    case .ready(let value):
                        KaraokeWords(track: value, poster: poster, inks: inks, time: time, direction: direction,
                                     picture: poster ? picture : nil, quiet: projected.quiet, outgoing: outgoing, intervals: clock)
                            .transaction { transaction in
                                if poster && reducedMotion {
                                    transaction.animation = nil
                                    transaction.disablesAnimations = true
                                }
                            }
                            .environment(\.posterReaderColors, poster ? inks.colors : nil)
                            .environment(\.posterPairViewport, CGSize(
                                width: bounds.size.width + bounds.safeAreaInsets.leading + bounds.safeAreaInsets.trailing,
                                height: (tabletop ? split?.minY : nil).map { $0 + bounds.safeAreaInsets.top }
                                    ?? (bounds.size.height + bounds.safeAreaInsets.top + bounds.safeAreaInsets.bottom)))
                            .environment(\.posterSideBleed, poster && (!vertical || (split.map {
                                min($0.minX, bounds.size.width - $0.maxX) - margin * 1.5 >= 235
                            } ?? false)) ? sides : 0)
                            .id(playback.itemID)
                    case .waiting:
                        if playback.nowPlayingStatus.wait == nil { ProgressView("Finding lyrics…") }
                        else { Color.clear.accessibilityHidden(true) }
                    case .unavailable:
                        Color.clear.accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if hidden {
                    Color.clear.frame(height: 0).accessibilityHidden(true).allowsHitTesting(false)
                } else {
                    controls {
                        PlaybackScrubber(karaoke: true)
                        PlaybackTransport(tracksOnly: true)
                    }
                    .padding(.bottom, bottom)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, poster ? 12 : 0)
                    .padding(.vertical, poster ? 4 : 0)
                    .environment(\.posterTransportInk, poster ? inks.ink.color : nil)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { if poster { reveal() } })
            .simultaneousGesture(DragGesture(minimumDistance: 6).updating($touching) { _, active, _ in
                active = true
            }.onEnded { _ in if poster { reveal() } })
            // The resting stage, including its activity gestures, must not own the wake tap.
            .allowsHitTesting(!hidden)
            .overlay {
                if hidden {
                    KaraokeRevealButton(action: reveal)
                }
            }
            .task(id: mayRest ? lastContact : nil) {
                resting = false
                guard mayRest else { return }
                do { try await Task.sleep(for: .seconds(3.5)) } catch { return }
                if !Task.isCancelled, activity.allowsRest(for: playback.itemID) { resting = true }
            }
        }
        .background {
            if poster { LyricMVBackdrop(inks: inks) }
            else { backdrop.ignoresSafeArea() }
        }
        .environment(activity)
        .onPreferenceChange(KaraokeReaderActive.self) { [reading = Bindable(activity).reading] in
            reading.wrappedValue = $0
        }
        .alert("Couldn’t Change Lyric Timing", isPresented: Binding(get: { retry != nil }, set: { showing in
            if !showing, lyrics.syncIssue == .change, retry?.matches(item: playback.itemID, state: lyrics.state) == true {
                lyrics.syncIssue = nil
            }
        }), presenting: retry) { request in
            Button("Try Again") {
                guard !playback.isOfflinePlayback, request.matches(item: playback.itemID, state: lyrics.state) else { return }
                lyrics.setSynced(request.enabled)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your previous lyric timing is still in use.")
        }
        .background { boundaries }
        // Never freeze the playhead or turn the page blank while a style
        // loads. Only the most recent request for this track can take over.
        .task(id: requested) {
            guard let target = requested else { presented = nil; return }
            if let old = presented, old.item == target.item, old != target, playback.posterRunning {
                // One quiet interval after the *last* tap. A superseded
                // request must not even start laying out the intermediate
                // style. The old style's clock and draw loop stay mounted.
                do { try await Task.sleep(for: .milliseconds(150)) }
                catch { return }
                guard !Task.isCancelled, requested == target else { return }
                await PosterPairFaces.prepare(style: target.theme)
            }
            guard !Task.isCancelled, target == requested else { return }
            presented = target
        }
        .task(id: !screening && poster && scenePhase == .active ? compiled : nil) {
            if !screening, poster, scenePhase == .active, let compiled { await observeEdges(compiled) }
        }
        .onChange(of: !poster || scenePhase != .active || track == nil || playback.phase != .ready ? nil : playback.posterListenID, initial: true) { _, listen in
            if let listen { playback.presentPoster(listen: listen) }
        }
        .onChange(of: source, initial: true) { _, value in
            compiled = value
            self.score = track.map { LyricMVScore(track: $0) }
            intervals = clock
            marker = boundary(at: playback.posterTime)
        }
        .onChange(of: poster ? item : nil, initial: true) { _, presented in
            guard let presented else { visiblePalette = nil; return }
            if visiblePalette == nil { visiblePalette = palette }
            // During a skip keep the previous ground, including in the loading
            // interval. Freeze the new small accent and picture on entry.
            if track != nil { playback.holdPosterPalette(palette, for: presented, picture: picture) }
        }
        .onChange(of: poster && track != nil) { _, ready in
            if ready { playback.holdPosterPalette(palette, for: item, picture: picture) }
        }
        .onChange(of: playback.itemID) {
            activity.menuOpen = false
            reveal()
        }
        .onChange(of: state, initial: true) { _, newState in
            if case .ready(let track) = newState, !track.isSynced { poster = false }
        }
        .preferredColorScheme(poster && inks.ground.isPale ? .light : .dark)
        .foregroundStyle(poster ? inks.ink.color : .white)
        .tint(poster ? inks.ink.color : .white)
        .accessibilityAction(.escape) { dismiss() }
        .accessibilityHidden(screening)
        .fullScreenCover(isPresented: $screening, onDismiss: {
            reveal()
            // The shortcut's menu has closed; return to its persistent trigger.
            if case .ready = content { optionsFocused = true }
        }) {
            CutVersePlayer(lyrics: lyrics)
        }
        // A skip to a track with no words belongs in Lyrics, which already
        // handles instrumental, unavailable and retry states.
        .onChange(of: !screening && state == .unavailable, initial: true) { _, unavailable in
            if unavailable { dismiss() }
        }
    }

    private var backdrop: some View {
        KaraokePalette.base.overlay {
            if let image = playback.artwork, !reduceTransparency, contrast != .increased {
                GeometryReader { bounds in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: bounds.size.width, height: bounds.size.height)
                        .scaleEffect(1.25)
                        .blur(radius: 64, opaque: true)
                        .overlay {
                            LinearGradient(colors: [Color(WharfColor.hex(0x080E21)).opacity(0.69),
                                                    Color(WharfColor.hex(0x050C1C)).opacity(0.72),
                                                    Color(WharfColor.hex(0x070E21)).opacity(0.82)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                        .clipped()
                }
            }
        }
        .transaction { $0.animation = nil }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func header(_ state: KaraokeContent, compact: Bool, inks: LyricMVInks) -> some View {
        let title = KaraokeHeaderTitle(title: playback.title,
                                       artist: compact && typeSize > .large ? nil : playback.artist,
                                       artwork: poster ? (playback.posterPicture ?? playback.preparedPosterCover?.picture) : playback.artwork, compact: compact,
                                       muted: poster ? inks.muted.color : KaraokePalette.next,
                                       accessibilityPoster: poster && typeSize.isAccessibilitySize)
        // iPad pointer hover doesn't reliably show a system help tooltip.
        // Keep the callout inside the title slot, clear of the words and buttons.
        .overlay(alignment: .trailing) {
            if hoveringStyle {
                Text("Change Style")
                    .font(.system(size: 14, weight: .medium))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [playback.title, playback.artist].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityValue(Text(verbatim: playback.nowPlayingStatus.wait ?? playback.playerStateLabel ?? ""))
        .accessibilityAddTraits(.isHeader)
        .accessibilityShowsLargeContentViewer {
            Text(verbatim: [playback.title, playback.artist].compactMap { $0 }.joined(separator: "\n"))
        }
        let actions = HStack(spacing: 10) {
            changeStyle(for: state)
            if case .ready(let value) = state {
                options(for: value).id(playback.itemID)
            }
            Button { dismiss() } label: {
                KaraokeHeaderIcon.close
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Karaoke")
            .accessibilityHint("Returns to Lyrics without pausing.")
            .accessibilityIdentifier("nowPlaying.karaoke.close")
        }
        return HStack(spacing: 10) {
            title
            actions.fixedSize().layoutPriority(1)
        }
    }

    @ViewBuilder private func changeStyle(for state: KaraokeContent) -> some View {
        if case .ready(let value) = state, value.isSynced {
            let item = playback.itemID
            let listen = playback.posterListenID
            Button {
                guard item == playback.itemID, listen == playback.posterListenID, content == .ready(value) else { return }
                if poster {
                    playback.changePosterTheme(listen: listen)
                } else {
                    // Presentation reuses this listen's last card, if any.
                    poster = true
                }
            } label: {
                KaraokeHeaderIcon.style
            }
            .buttonStyle(.plain)
            .onHover { hoveringStyle = $0 }
            .onDisappear { hoveringStyle = false }
            .accessibilityShowsLargeContentViewer {
                Label("Change Style", systemImage: KaraokeHeaderIcon.style.rawValue)
            }
            .accessibilityLabel("Change Style")
            .accessibilityHint(poster ? Text("Tries another Poster Pop theme without changing playback.")
                                      : Text("Switches to Poster Pop without changing playback."))
            .accessibilityIdentifier("nowPlaying.karaoke.changeStyle")
            .id(item)
        }
    }

    private func options(for value: TrackLyrics) -> some View {
        let item = playback.itemID
        return Menu {
            stylePicker(for: value, item: item)
            if value.isSynced {
                Button("CutVerse XL", systemImage: "film") {
                    guard playback.itemID == item, synced == value else { return }
                    screening = true
                }
                .accessibilityIdentifier("nowPlaying.karaoke.cutVerse")
            }
            if let saved = value.savedSync, !playback.isOfflinePlayback {
                LyricTimingChoice(saved: saved) { enabled in
                    guard playback.itemID == item, lyrics.state == .loaded(value) else { return }
                    lyrics.setSynced(enabled)
                }
                .disabled(lyrics.syncPhase == .changing)
            }
            // Observe a stable menu entry, not the always-mounted trigger.
            Button("Copy Original Lyrics", systemImage: "doc.on.doc") {
                guard playback.itemID == item, content == .ready(value) else { return }
                UIPasteboard.general.string = value.original.text
            }
            .onAppear { activity.menuOpen = true }
            .onDisappear { activity.menuOpen = false }
            TrackReadingMenuItems(readings: playback.readings)
        } label: {
            KaraokeHeaderIcon.options
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Lyrics Options")
        .accessibilityIdentifier("nowPlaying.karaoke.options")
        .accessibilityFocused($optionsFocused)
        .trackReadingPresentation(readings: playback.readings)
    }

    private func posterHint(_ value: TrackLyrics) -> Text {
        if !value.isSynced { return Text("Poster Pop needs timed lyrics.") }
        if reducedMotion { return Text("Highlights the current word or line without animation.") }
        if value.hasWordTiming {
            return Text("Varies the lettering and highlights the current word or line.")
        }
        return Text("Varies the lettering and highlights the current line.")
    }

    private func stylePicker(for value: TrackLyrics, item: UUID) -> some View {
        let listen = playback.posterListenID
        let choice = Binding<Bool>(get: { value.isSynced && poster }, set: { show in
            guard item == playback.itemID, listen == playback.posterListenID, content == .ready(value) else { return }
            poster = show && value.isSynced
        })
        return Section("Style") {
            Picker("Karaoke Style", selection: choice) {
                Text("Classic").tag(false)
                    .accessibilityHint("Shows the lyrics without the poster effect.")
                if value.isSynced {
                    Text("Poster Pop").tag(true)
                        .accessibilityHint(posterHint(value))
                }
            }
            .pickerStyle(.inline)
            .accessibilityLabel("Karaoke Style")
            .accessibilityValue(choice.wrappedValue ? Text("Poster Pop") : Text("Classic"))
            if !value.isSynced {
                // Inline menu pickers can ignore disabled on individual tags.
                // Keep Classic checked, and expose no alternate selection.
                Button("Poster Pop") {}.disabled(true)
                    .accessibilityHint(posterHint(value))
                Text("Poster Pop needs timed lyrics.")
            }
        }
    }
}

/// Keep one native hit target above the changing lyric rows through touch-up.
private struct KaraokeRevealButton: UIViewRepresentable {
    let action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .custom)
        button.accessibilityLabel = String(localized: "Show Playback Controls")
        button.addTarget(context.coordinator, action: #selector(Coordinator.activate), for: .primaryActionTriggered)
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.action = action
        if button.isEnabled != context.environment.isEnabled {
            button.isEnabled = context.environment.isEnabled
        }
    }

    @MainActor final class Coordinator: NSObject {
        var action: (() -> Void)?
        @objc func activate() { action?() }
    }
}

/// Style only. Tracking, accessibility adjustments, seek commits and transport
/// intent all remain with the same native controls as ordinary Now Playing.
@MainActor enum KaraokeControls {
    static func style(_ slider: UISlider, poster: Bool = false) {
        // The Classic rim separates the white thumb from the white elapsed track.
        let rim: CGFloat = poster ? 0 : 2
        let size = CGSize(width: 14 + 2 * rim, height: 14 + 2 * rim)
        let thumb = UIGraphicsImageRenderer(size: size).image { context in
            let bounds = CGRect(origin: .zero, size: size)
            if !poster {
                UIColor(KaraokePalette.base).setFill()
                context.cgContext.fillEllipse(in: bounds)
            }
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: bounds.insetBy(dx: rim, dy: rim))
        }
        func track(alpha: CGFloat) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 7, height: 5)).image { _ in
                UIColor.white.withAlphaComponent(alpha).setFill()
                UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 7, height: 5), cornerRadius: 2.5).fill()
            }.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 3, bottom: 0, right: 3))
        }
        slider.setThumbImage(thumb, for: .normal)
        slider.setMinimumTrackImage(track(alpha: 1), for: .normal)
        // 42% white over the Increase Contrast base (#10182A) gives ~4:1
        // against the base and ~4.4:1 against the elapsed track.
        slider.setMaximumTrackImage(track(alpha: poster ? 0.52 : 0.42), for: .normal)
    }

    @ViewBuilder static func icon(_ symbol: String) -> some View {
        if symbol == "play.circle.fill" || symbol == "pause.circle.fill" {
            let play = symbol == "play.circle.fill"
            Image(systemName: play ? "play.fill" : "pause.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(KaraokePalette.base)
                .offset(x: play ? 1.5 : 0)
                .frame(width: 65, height: 65)
                .background(.white, in: Circle())
        } else {
            Image(systemName: symbol).font(.system(size: 31, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }
}
