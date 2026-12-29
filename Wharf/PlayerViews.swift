import AVKit
import SwiftUI

// MARK: - Video

struct PlayerViewControllerView: UIViewControllerRepresentable {
    let presentation: VideoPlaybackPresentation
    let viewer: ViewerCenter

    func makeUIViewController(context: Context) -> VideoPlayerHost {
        VideoPlayerHost()
    }

    func updateUIViewController(_ host: VideoPlayerHost, context: Context) {
        if host.presentation !== presentation {
            host.presentation?.detach(from: host)
            host.presentation = presentation
        }
        presentation.viewer = viewer
        presentation.attach(to: host)
    }

    static func dismantleUIViewController(_ host: VideoPlayerHost, coordinator: ()) {
        host.presentation?.detach(from: host)
    }
}

struct VideoViewerScreen: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    /// Full screen on iPhone; false when replacing the iPad file list.
    let presented: Bool
    @State private var showQueue = false

    var body: some View {
        let itemID = playback.itemID
        // A split view shares one status bar with the sidebar. Leave its
        // navigation and status areas in the window appearance on iPad;
        // only a full-screen presentation owns the whole dark surround.
        ViewerChrome(title: playback.currentName ?? "", inColumn: false, barBackground: presented ? WharfColor.playerSurround : nil) {
            viewer.closeVideo(for: itemID)
        } actions: {
            if let file = playback.fileForActions {
                Button { viewer.share(file) } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
                FileActionsMenu(file: file, showQueue: { showQueue = true }, showsShare: false, videoItemID: itemID)
            } else if playback.isOfflinePlayback {
                FileActionsMenu(file: nil, videoItemID: itemID)
            }
        } content: {
            ZStack {
                WharfColor.playerSurround.ignoresSafeArea(edges: presented ? .all : .bottom)
                switch playback.phase {
                case .ready:
                    if let presentation = playback.videoPresentation {
                        PlayerViewControllerView(presentation: presentation, viewer: viewer)
                            .ignoresSafeArea(edges: presented ? .bottom : [])
                    }
                case .loading:
                    ProgressView("Loading…").tint(.white).foregroundStyle(.white)
                case .failed(let failure):
                    PlaybackFailureView(failure: failure)
                case .idle:
                    EmptyView()
                }
            }
            .environment(\.colorScheme, .dark)
        }
        .sheet(isPresented: playback.queueSheet($showQueue)) { NavigationStack { UpNextView() } }
        .modifier(DarkPresentation(enabled: presented))
        .viewerActions(.video)
    }
}

/// White status ink over the dark surround, only when presented full screen.
private struct DarkPresentation: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.preferredColorScheme(.dark) } else { content }
    }
}

/// Done, title and actions for a viewer. Presented, they're its navigation
/// bar. In the iPad column they're a row of the column itself: a nested
/// stack's toolbar would merge into the folder's navigation bar.
struct ViewerChrome<Content: View, Actions: View>: View {
    let title: String
    let inColumn: Bool
    var barBackground: Color?
    /// The editor's unsaved indicator beside the title.
    var unsaved = false
    var minimizesPlayback = false
    var usesDoneForMinimize = false
    var visualizer: AnyView? = nil
    let done: () -> Void
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    var body: some View {
        if inColumn {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button("Done", action: done).frame(minHeight: 44)
                        .accessibilityHint(minimizesPlayback ? Text("Returns to the previous screen without changing playback.") : Text(verbatim: ""))
                    Spacer(minLength: 0)
                    HStack(spacing: 4) { actions }.frame(minHeight: 44)
                }
                .overlay {
                    HStack(spacing: 6) {
                        Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                        if unsaved {
                            Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 96)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(title))
                    .accessibilityValue(unsaved ? Text("Unsaved Changes") : Text(verbatim: ""))
                    .accessibilityAddTraits(.isHeader)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .background(barBackground ?? Color.clear)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            NavigationStack {
                content
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar(.visible, for: .navigationBar)
                    .toolbarBackground(barBackground ?? Color.clear, for: .navigationBar)
                    .toolbarBackground(barBackground == nil ? .automatic : .visible, for: .navigationBar)
                    .toolbarColorScheme(barBackground == nil ? nil : .dark, for: .navigationBar)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            if minimizesPlayback && !usesDoneForMinimize {
                                Button(action: done) { Image(systemName: "chevron.down") }
                                    .accessibilityLabel("Minimize Player")
                                    .accessibilityHint("Returns to the previous screen without changing playback.")
                            } else {
                                Button("Done", action: done)
                                    .accessibilityHint(minimizesPlayback ? Text("Returns to the previous screen without changing playback.") : Text(verbatim: ""))
                            }
                        }
                        if minimizesPlayback && !usesDoneForMinimize {
                            ToolbarItem(placement: .principal) {
                                Color.clear.frame(width: 1, height: 1)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(Text(title))
                                    .accessibilityAddTraits(.isHeader)
                            }
                        }
                        if let visualizer {
                            ToolbarItem(placement: .topBarTrailing) { visualizer }
                            ToolbarSpacer(.fixed, placement: .topBarTrailing)
                        }
                        ToolbarItemGroup(placement: .topBarTrailing) { actions }
                    }
            }
        }
    }
}

struct FileActionsMenu: View {
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var playback: PlaybackController
    let file: FileRef?
    var showQueue: (() -> Void)? = nil
    var showsShare = true
    var videoItemID: UUID?

    var body: some View {
        Menu {
            if let showQueue { Button("Up Next", systemImage: "list.bullet", action: showQueue) }
            if let file {
                if showsShare { Button("Share", systemImage: "square.and.arrow.up") { viewer.share(file) } }
                ViewerFileTransferActions(file: file)
                Button("Get Info", systemImage: "info.circle") { viewer.infoFile = file }
            }
            if let videoItemID {
                if playback.phase == .ready && playback.hasVideo {
                    Toggle(isOn: Binding(
                        get: { playback.backgroundAudioEnabled },
                        set: { playback.setBackgroundAudioEnabled($0, for: videoItemID) }
                    )) { Label("Play Audio in Background", systemImage: "headphones") }
                }
                Button("Stop Playback", systemImage: "stop.fill", role: .destructive) {
                    viewer.closeVideo(for: videoItemID)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("More")
    }
}

/// Normal browser files only. Offline Playback never yields a `FileRef`.
private struct ViewerFileTransferActions: View {
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var model: AppModel
    let file: FileRef

    var body: some View {
        if viewer.canDownload(from: file.location) {
            Button("Download…", systemImage: "arrow.down.to.line") { viewer.download(file) }
        }
        if model.canCacheForOffline(file) {
            Button("Cache for Offline Playback", systemImage: "play.rectangle") { model.cacheForOffline(file) }
        }
        Button("Copy To…", systemImage: "doc.on.doc") { viewer.copy(file) }
    }
}

struct PlaybackFailureView: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let failure: PlaybackFailure

    var body: some View {
        let name = playback.currentName ?? ""
        // The shared state's look (spec §3.4), kept as a plain
        // ContentUnavailableView because it also sits inside Now Playing's
        // controls and scroll view.
        ContentUnavailableView {
            switch failure {
            case .unsupported: Label("Can't Play “\(name)”", systemImage: "exclamationmark.triangle")
            case .cacheMissing: Label("No Longer Cached", systemImage: "exclamationmark.triangle")
            case .read: Label("Couldn't Read “\(name)”", systemImage: "exclamationmark.triangle")
            }
        } description: {
            Group {
                switch failure {
                case .unsupported:
                    Text("This file's format isn't supported.")
                case .cacheMissing:
                    Text("This item isn’t available offline. To play it offline again, reconnect and cache it from its original location.")
                case .read(let code):
                    VStack(spacing: 6) {
                        Text(playback.isOfflinePlayback ? PlaybackText.cachedReadMessage() : PlaybackText.readMessage(code: code))
                        if playback.elapsed > 0 { Text("Stopped at \(PlaybackText.time(playback.elapsed))") }
                        if playback.backgroundAudioResetForRetry {
                            Text("Background audio is off. After retrying, you can turn it back on in More.")
                        }
                    }
                }
            }
            .foregroundStyle(WharfColor.mutedForeground)
        } actions: {
            // At accessibility sizes the bordered buttons wrap and grow, so
            // keep Close Player and its consequence right under the message.
            VStack(spacing: 12) {
                if dynamicTypeSize.isAccessibilitySize { closeButton }
                if failure == .unsupported, let file = playback.fileForActions {
                    if viewer.canDownload(from: file.location) {
                        Button("Download…", systemImage: "arrow.down.to.line") { viewer.download(file) }
                            .wharfSecondaryButton()
                    }
                    Button("Copy To…") { viewer.copy(file) }.wharfSecondaryButton()
                }
                if case .read(let code) = failure, code != "playlist_changed", playback.current != nil || playback.isOfflinePlayback {
                    Button("Try Again") { playback.retry() }.buttonStyle(.wharfPrimaryInline)
                }
                if playback.hasNext { Button("Skip to Next File") { playback.next() }.wharfSecondaryButton() }
                if !dynamicTypeSize.isAccessibilitySize { closeButton }
            }
        }
    }

    private var closeButton: some View {
        let notice = playback.failureCloseNotice
        return VStack(spacing: 2) {
            Button("Close Player", role: .destructive, action: close)
                .buttonStyle(.wharfRowAction)
                .accessibilityHint(notice ?? playback.closePlayerHint)
            if let notice {
                notice.font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        }
    }

    private func close() {
        playback.close()
        viewer.surface = nil
    }
}

// MARK: - Audio

/// What VoiceOver says for the Now Playing scrubber and speed control. The
/// visible text stays as clock digits (0:31) and "1×"; spoken values use
/// words so VoiceOver doesn't read colons or the × sign.
enum PlaybackSpeech {
    /// A whole number of seconds in full system units: "1 minute, 12 seconds".
    static func duration(_ seconds: Double, locale: Locale = .autoupdatingCurrent) -> String {
        let value = seconds.isFinite ? max(0, seconds) : 0
        let whole = Duration.seconds(Int64(value.rounded(.toNearestOrEven)))
        return whole.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale))
    }

    /// The scrubber's value: "31 seconds of 1 minute, 12 seconds", or just the
    /// position while the length is unknown.
    static func position(elapsed: Double, duration total: Double?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let total, total.isFinite, total > 0 else { return duration(elapsed, locale: locale) }
        let elapsedText = duration(min(elapsed, total), locale: locale)
        let totalText = duration(total, locale: locale)
        return String(localized: "\(elapsedText) of \(totalText)", locale: locale)
    }

    /// The rate number as shown: "1", "1.5", "0.75".
    private static func rateNumber(_ rate: Float, locale: Locale) -> String {
        Double(rate).formatted(.number.precision(.fractionLength(0...2)).locale(locale))
    }

    /// Visible rate: "1×", "1.5×".
    static func rateLabel(_ rate: Float, locale: Locale = .autoupdatingCurrent) -> String {
        rateNumber(rate, locale: locale) + "×"
    }

    /// Spoken rate: "1 times", "1.5 times".
    static func rateValue(_ rate: Float, locale: Locale = .autoupdatingCurrent) -> String {
        let number = rateNumber(rate, locale: locale)
        return String(localized: "\(number) times", locale: locale)
    }
}

enum NowPlayingPalette {
    static func surface(_ colorScheme: ColorScheme) -> Color {
        Color(WharfColor.hex(colorScheme == .dark ? 0x1C1C1E : 0xFFFFFF))
    }

    static func detail(_ colorScheme: ColorScheme) -> Color {
        Color(WharfColor.hex(colorScheme == .dark ? 0xA8ABB2 : 0x636366))
    }

    static func timedNeighbor(_ colorScheme: ColorScheme) -> Color {
        Color(WharfColor.hex(colorScheme == .dark ? 0xA8ABB2 : 0x565963))
    }
}

extension EnvironmentValues {
    /// Poster Pop supplies its foreground ink. Classic keeps its original white controls.
    @Entry var posterTransportInk: Color? = nil
}

private extension KaraokeControls {
    static func style(_ slider: UISlider, ink: Color?) {
        style(slider, poster: ink != nil)
        guard let ink else { return }
        // Preserve the poster thumb, track end caps and unplayed track's alpha.
        let tint = UIColor(ink)
        func tinted(_ image: UIImage?) -> UIImage? {
            guard let image else { return nil }
            let result = image.withTintColor(tint, renderingMode: .alwaysOriginal)
            return image.capInsets == .zero ? result : result.resizableImage(withCapInsets: image.capInsets)
        }
        slider.setThumbImage(tinted(slider.thumbImage(for: .normal)), for: .normal)
        slider.setMinimumTrackImage(tinted(slider.minimumTrackImage(for: .normal)), for: .normal)
        slider.setMaximumTrackImage(tinted(slider.maximumTrackImage(for: .normal)), for: .normal)
    }

    @ViewBuilder static func icon(_ symbol: String, ink: Color?) -> some View {
        if let ink {
            if symbol == "play.circle.fill" || symbol == "pause.circle.fill" {
                // The monochrome symbol cuts through to the poster inside the Classic circle.
                Image(systemName: symbol).resizable()
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(ink)
                    .frame(width: 65, height: 65)
                    .contentShape(Circle())
            } else {
                icon(symbol).colorMultiply(ink)
            }
        } else {
            icon(symbol)
        }
    }
}

/// Commit directly from the native control on touch-up, rather than relying on
/// the order SwiftUI delivers the binding and editing callbacks during layout.
struct PlaybackPositionSlider: UIViewRepresentable {
    let item: UUID
    let elapsed: Double
    let total: Double
    let karaoke: Bool
    let ink: Color?
    let activity: KaraokeActivity?
    let preview: (UUID, Double?) -> Void
    let commit: (UUID, Double) -> Void

    func makeUIView(context: Context) -> UISlider {
        let control = UISlider()
        if karaoke { KaraokeControls.style(control, ink: ink) }
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        context.coordinator.install(on: control)
        return control
    }

    static func dismantleUIView(_ slider: UISlider, coordinator: Coordinator) {
        slider.removeTarget(coordinator, action: nil, for: .allEvents)
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        if karaoke, context.coordinator.owner.ink != ink {
            KaraokeControls.style(slider, ink: ink)
        }
        context.coordinator.owner = self
        slider.isEnabled = context.environment.isEnabled
        guard !slider.isTracking, context.coordinator.touchItem == nil else { return }
        slider.maximumValue = Float(max(0.01, total))
        slider.value = Float(elapsed)
    }

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    @MainActor final class Coordinator: NSObject {
        var owner: PlaybackPositionSlider
        private(set) var touchItem: UUID?
        init(owner: PlaybackPositionSlider) { self.owner = owner }

        func install(on slider: UISlider) {
            slider.addTarget(self, action: #selector(begin), for: .touchDown)
            slider.addTarget(self, action: #selector(change), for: .valueChanged)
            slider.addTarget(self, action: #selector(finish), for: [.touchUpInside, .touchUpOutside])
            slider.addTarget(self, action: #selector(cancel), for: .touchCancel)
        }

        // A stationary thumb is already in use. A value change, including one
        // delivered as tracking ends, is never a second touch-up.
        @objc private func begin(_ slider: UISlider) {
            touchItem = owner.item
            owner.activity?.tracking = owner.item
            owner.preview(owner.item, Double(slider.value))
        }
        @objc private func change(_ slider: UISlider, event: UIEvent?) {
            if touchItem == owner.item {
                owner.preview(owner.item, Double(slider.value))
            } else if event?.type == .presses {
                owner.commit(owner.item, Double(slider.value))
            }
        }
        private func endTouch() -> UUID? {
            guard let item = touchItem else { return nil }
            touchItem = nil
            if owner.activity?.tracking == item { owner.activity?.tracking = nil }
            return item
        }
        @objc private func finish(_ slider: UISlider) {
            guard let item = endTouch(), item == owner.item else { return }
            owner.commit(item, Double(slider.value))
        }
        @objc private func cancel(_ slider: UISlider) {
            if let item = endTouch() { owner.preview(item, nil) }
        }
    }
}

struct PlaybackTimeRow: View {
    let elapsed: Double
    let total: Double
    let wait: String?
    let karaoke: Bool
    var reconnection: PlaybackController.Reconnection? = nil
    @ScaledMetric(relativeTo: .footnote) private var karaokeSize: CGFloat = 14

    // Read the actual gap after both native clocks have taken their ideal widths.
    // The overlay never participates in sizing the time row or the transport.
    private struct ClockGap: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
            value = nextValue() ?? value
        }
    }

    private var elapsedClock: some View {
        Text(PlaybackText.time(elapsed)).monospacedDigit().fixedSize()
    }

    @ViewBuilder private var remainingClock: some View {
        if total > 0 && total.isFinite {
            Text("−\(PlaybackText.time(total - elapsed))").monospacedDigit().fixedSize()
        }
    }

    var body: some View {
        Group {
            if let reconnection, let wait {
                // Never elide an interruption or reduce the stopped state to
                // a spinner. Try both complete phrases, then take our own line.
                ViewThatFits(in: .horizontal) {
                    inlineStatus(wait, spinning: reconnection.showsSpinner)
                    if let short = reconnection.shorterWait {
                        inlineStatus(short, spinning: true)
                    }
                    VStack(spacing: 2) {
                        clocks(wait: nil)
                        status(wait, spinning: reconnection.showsSpinner)
                    }
                }
            } else {
                clocks(wait: wait)
            }
        }
        .font(karaoke ? .system(size: karaokeSize) : .footnote)
        // The scrubber speaks position; the track summary speaks the complete wait.
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(true)
    }

    private func inlineStatus(_ message: String, spinning: Bool) -> some View {
        HStack(spacing: 8) {
            elapsedClock.frame(maxWidth: .infinity, alignment: .leading)
            status(message, spinning: spinning).fixedSize()
            // No duration yet: reserve the same width on the right so the
            // retry indicator stays centered before the first note, too.
            Group {
                if total > 0 && total.isFinite { remainingClock }
                else { elapsedClock.hidden() }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(minHeight: PlaybackWaitCue.box)
    }

    private func status(_ message: String, spinning: Bool) -> some View {
        HStack(spacing: 6) {
            if spinning {
                PlaybackWaitCue().frame(width: PlaybackWaitCue.box, height: PlaybackWaitCue.box)
            }
            Text(verbatim: message).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityHidden(true)
    }

    private func clocks(wait: String?) -> some View {
        let clearance: CGFloat = 8
        let gapWidth = wait == nil ? 4 : PlaybackWaitCue.box + 2 * clearance
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                elapsedClock
                Spacer(minLength: gapWidth)
                    .frame(height: 1)
                    .anchorPreference(key: ClockGap.self, value: .bounds) { $0 }
                remainingClock
            }
            .frame(minHeight: 18)
            .overlayPreferenceValue(ClockGap.self) { anchor in
                if let wait, let anchor {
                    GeometryReader { proxy in
                        let gap = proxy[anchor]
                        let inset = max(gap.minX, proxy.size.width - gap.maxX) + clearance
                        PlaybackWaitCue(message: wait, centeredWidth: proxy.size.width - 2 * inset,
                                        gapCenter: gap.midX)
                    }
                    .allowsHitTesting(false)
                }
            }
            // No space even for the indicator. Keep both clocks and give the
            // full status its own line instead of clipping it or omitting it.
            VStack(spacing: 2) {
                elapsedClock.frame(maxWidth: .infinity, alignment: .leading)
                if let wait {
                    Text(verbatim: wait).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                remainingClock.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

/// One drawing, not two competing progress controls or a second accessible label.
private struct PlaybackWaitCue: View {
    static let box: CGFloat = 18
    var message: String? = nil
    var centeredWidth: CGFloat = 0
    var gapCenter: CGFloat = 0
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .footnote) private var diameter: CGFloat = 14
    @State private var visible = false

    var body: some View {
        let box = Self.box
        let spacing: CGFloat = 6
        let sign: CGFloat = direction == .rightToLeft ? -1 : 1
        let radius = min(diameter, box) / 2
        let still = reduceMotion || !visible || scenePhase != .active
        TimelineView(.animation(minimumInterval: 0.125, paused: still)) { tick in
            let step = still ? 0 : Int(tick.date.timeIntervalSinceReferenceDate * 8) % 8
            Canvas { context, size in
                let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                var x = mid.x
                if let message {
                    let label = context.resolve(Text(verbatim: message).font(.footnote))
                    let unconstrained = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                    let measured = label.measure(in: unconstrained)
                    if centeredWidth < box { x = gapCenter }
                    // Keep the whole localized phrase or just the indicator, never a fragment.
                    if box + spacing + ceil(measured.width) <= centeredWidth, measured.height <= ceil(size.height) {
                        let labelX = mid.x + sign * (box + spacing) / 2
                        context.draw(label, at: CGPoint(x: labelX, y: mid.y), anchor: .center)
                        x = mid.x - sign * (measured.width + spacing) / 2
                    }
                }
                let rect = CGRect(x: -1, y: -radius, width: 2, height: radius * 0.56)
                let spoke = Path(roundedRect: rect, cornerRadius: 1)
                context.translateBy(x: x, y: mid.y)
                for index in 0..<8 {
                    context.opacity = 1 - 0.1 * Double((step - index + 8) % 8)
                    context.fill(spoke, with: .foreground)
                    context.rotate(by: .degrees(45))
                }
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}

/// Keep the same live actions as the phone menu, including their labels,
/// hints, roles and authorization checks. The popover closes before the
/// chosen action can ask the viewer to present another sheet.
private struct PlayerOptionRow: PrimitiveButtonStyle {
    let choose: (@escaping @MainActor () -> Void) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            choose { configuration.trigger() }
        } label: {
            configuration.label
                .labelStyle(.titleAndIcon)
                .font(.body)
                .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The safe pane below the toolbar can be a sheet or a split-view detail.
/// Keep tall panes stacked, even when the window itself is landscape.
struct NowPlayingLandscapeLayout {
    let horizontalInset: CGFloat = 24
    let gap: CGFloat = 32
    let sleeve: CGFloat
    let height: CGFloat
    let controlsWidth: CGFloat
    let panelWidth: CGFloat
    let accessibility: Bool
    let transportHeight: CGFloat = 76
    var scrollHeight: CGFloat { max(0, height - transportHeight) }
    var fitsControls: Bool { !accessibility || scrollHeight >= transportHeight }
    private let minimumReaderWidth: CGFloat
    var fitsReader: Bool { fitsControls && panelWidth >= minimumReaderWidth }
    var buttonSpacing: CGFloat { min(24, max(accessibility ? 5 : 8, (controlsWidth - 264) / 4)) }

    init?(pane: CGSize, accessibility: Bool = false) {
        guard pane.width >= 540, pane.height < 420 else { return nil }
        self.accessibility = accessibility
        minimumReaderWidth = accessibility ? 300 : 180
        height = pane.height
        let insetWidth = pane.width - 2 * horizontalInset
        // Reserve the five native targets and their four minimum gaps.
        let panelLimit = pane.width - horizontalInset - gap - 296
        sleeve = max(0, floor(min(insetWidth * 0.4, pane.height - 24,
                                  accessibility ? 200 : 360, panelLimit - horizontalInset)))
        // The wider AX slot belongs to all sections, even when the art is
        // smaller. Switching tabs must not move the playback controls.
        if accessibility {
            controlsWidth = max(284, floor(insetWidth * 0.42))
            panelWidth = pane.width - horizontalInset - gap - controlsWidth
        } else {
            panelWidth = horizontalInset + sleeve
            controlsWidth = insetWidth - gap - sleeve
        }
    }

    func controlRows(heights: [CGFloat]) -> (tops: [CGFloat], height: CGFloat) {
        let padding: CGFloat = accessibility ? 8 : 0
        let clearance: CGFloat = accessibility ? 32 : 0
        let spacing: CGFloat
        if accessibility {
            // Title, seek, speed/output. Tighten up to fit all three before
            // sending the last row below the fold. The selector scrolls too.
            let free = scrollHeight - padding - clearance - heights.prefix(3).reduce(0, +)
            spacing = min(12, max(8, free / 2))
        } else {
            spacing = max(8, (sleeve - heights.reduce(0, +)) / CGFloat(max(1, heights.count - 1)))
        }
        var tops: [CGFloat] = []
        var y = padding
        for (index, height) in heights.enumerated() {
            if index > 0 { y += spacing }
            if accessibility, index == 2, y + height + clearance > scrollHeight {
                // Never start with half a speed/route target at the divider.
                y = max(y, scrollHeight + padding)
            }
            tops.append(y)
            y += height
        }
        return (tops, y + clearance)
    }
}

/// Keep each block at its intrinsic height, distributing only the space
/// left over after text wrapping. No empty row when a song has no tabs.
private struct LandscapeControlStack: Layout {
    let columns: NowPlayingLandscapeLayout
    private var rowProposal: ProposedViewSize { .init(width: columns.controlsWidth, height: nil) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = columns.controlRows(heights: subviews.map { $0.sizeThatFits(rowProposal).height })
        return CGSize(width: columns.controlsWidth, height: rows.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = columns.controlRows(heights: subviews.map { $0.sizeThatFits(rowProposal).height })
        for (block, top) in zip(subviews, rows.tops) {
            block.place(at: CGPoint(x: bounds.midX, y: bounds.minY + top), anchor: .top, proposal: rowProposal)
        }
    }
}

/// Observe delayed lyric results even while the player clock is paused.
/// The toolbar, picker and displayed section use the same snapshot.
private struct PlayerPane<Content: View>: View {
    @ObservedObject var lyrics: LyricsCoordinator
    @ViewBuilder var content: (LyricsLoadState) -> Content

    var body: some View { content(lyrics.state) }
}

/// In one column the reader, transport and scrolling details each have a
/// real viewport. Neither a long title nor changing tabs can displace Play.
struct PinnedPlayerLayout {
    let width: CGFloat
    let height: CGFloat
    let transportHeight: CGFloat = 76
    let detailsHeight: CGFloat
    var panelHeight: CGFloat { max(0, height - transportHeight - detailsHeight) }
    var buttonSpacing: CGFloat { min(24, max(0, (width - 264) / 4)) }

    init?(pane: CGSize, accessibility: Bool, columns: NowPlayingLandscapeLayout?) {
        // Regular-height tablet and wide unfolded panes keep their player.
        guard accessibility, columns?.fitsReader != true, pane.width < 540 || pane.height < 420 else { return nil }
        width = min(pane.width, max(284, min(520, pane.width - 48)))
        height = pane.height
        let room = max(0, height - transportHeight)
        // Reserve the larger part for the lyric and its tools. Even a short
        // window can scroll a full-size section button into view.
        detailsHeight = min(240, max(80, floor(room / 3)), room / 2)
    }
}

/// In a shared scroll the lyrics can be below several screens of controls.
/// Do not scroll away from Play for a spinner, or jump twice on a late result.
struct LyricDocumentReveal {
    private var waitingFor: UUID?
    mutating func open(item: UUID, blocked: Bool) { waitingFor = blocked ? nil : item }
    mutating func cancel() { waitingFor = nil }
    mutating func take(item: UUID, state: LyricsLoadState) -> Bool {
        guard waitingFor == item else { return false }
        switch state {
        case .idle, .loading: return false
        case .loaded, .failed: waitingFor = nil; return true
        case .unavailable, .instrumental: waitingFor = nil; return false
        }
    }
}

struct NowPlayingView: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var model: AppModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    var inColumn = false
    @State private var showingKaraoke = false
    @State private var showingVisualizer = false
    @State private var showsVisualizerTitle = false
    @AccessibilityFocusState private var visualizerFocused: Bool
    private var covered: Bool { showingKaraoke || showingVisualizer }
    @State private var lyricActivityConsent: UUID?
    @State private var playlistRequest: PlaylistTrackRequest?
    @State private var pendingPlaylist: PlaylistTrackRequest?
    @AccessibilityFocusState(for: .voiceOver) private var optionsFocused: Bool
    @State private var showingOptions = false
    private struct PendingOption {
        let itemID: UUID
        let fileID: UUID?
        let invoke: @MainActor () -> Void
    }
    @State private var pendingOption: PendingOption?

    // Native toolbar menus can retain the actions from the loading phase.
    // Rebuild when playback proves eligibility or the first playlist appears.
    private struct OptionsIdentity: Hashable {
        let item: UUID
        let eligible: Bool
        let offersQueue: Bool
        let hasLists: Bool
    }
    @State private var documentScrollPhase = ScrollPhase.idle
    @State private var documentReveal = LyricDocumentReveal()
    private var reading: LyricReadingPosition { viewer.lyricReadingPosition }

    private var sections: [PlayerSection] { playback.playerSections }

    var body: some View {
        PlayerPane(lyrics: playback.lyrics) { state in playerChrome(lyrics: state) }
    }

    private func playerChrome(lyrics: LyricsLoadState) -> some View {
        // Just like Videos, replace the browser stack with a single native
        // stack and toolbar. The iPad keeps a titled bar and a Done button;
        // the phone sheet keeps its chevron and visually hidden title.
        ViewerChrome(title: String(localized: "Now Playing"), inColumn: false,
                     minimizesPlayback: !playback.isPlayingEmail, usesDoneForMinimize: inColumn,
                     visualizer: visualizerTrack(in: lyrics).map { AnyView(visualizerButton(for: $0)) }) {
            viewer.surface = nil
        } actions: {
            if let file = playback.fileForActions {
                Button { viewer.share(file) } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
            }
            if inColumn {
                // Use the same native bar-button hit testing as Share. A Menu
                // with an oversized icon label only widened the capsule.
                Button { showingOptions = true } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Player Options")
                    .accessibilityIdentifier("player-options")
                    .accessibilityFocused($optionsFocused)
                    .popover(isPresented: $showingOptions) { optionPopover }
                    .onChange(of: playback.itemID) { _, _ in
                        pendingOption = nil
                        showingOptions = false
                    }
            } else {
                Menu {
                    playlistOptions
                    playerOptions
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Player Options")
                .accessibilityIdentifier("player-options")
                .accessibilityFocused($optionsFocused)
                .id(OptionsIdentity(item: playback.itemID, eligible: playback.playlistTrack != nil,
                                    offersQueue: sections.contains(.queue),
                                    hasLists: !model.localPlaylists.isRestoring && !model.localPlaylists.playlists.isEmpty))
            }
        } content: {
            GeometryReader { pane in
                playerBody(in: pane, lyrics: lyrics)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .onGeometryChange(for: Bool.self) { [inColumn] pane in
                pane.size.width >= (inColumn ? 640 : 375)
            } action: { showsVisualizerTitle = $0 }
            .environment(reading)
            .modifier(LyricActivityPresentation(liveLyrics: playback.liveLyrics, consent: $lyricActivityConsent))
            .background { NowPlayingPalette.surface(colorScheme).ignoresSafeArea() }
        }
        .accessibilityHidden(covered)
        .fullScreenCover(isPresented: $showingKaraoke, onDismiss: {
            reading.returnFromKaraoke()
            viewer.karaokeInColumn = nil
        }) {
            KaraokeView(lyrics: playback.lyrics, poster: $viewer.posterKaraoke)
        }
        .fullScreenCover(isPresented: $showingVisualizer, onDismiss: {
            viewer.karaokeInColumn = nil
            if viewer.surface == .nowPlaying, visualizerTrack(in: playback.lyrics.state) != nil {
                visualizerFocused = true
            }
        }) {
            CutVersePlayer(lyrics: playback.lyrics, fromNowPlaying: true)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(NowPlayingPalette.surface(colorScheme))
        .onAppear { _ = model.localPlaylists }
        .playlistTrackSheet($playlistRequest, inPlayer: true, receipt: $viewer.playerPlaylistReceipt,
                            onDismiss: { optionsFocused = true })
        .viewerActions(.nowPlaying)
    }

    private func openKaraoke() {
        guard !covered, viewer.surface == .nowPlaying else { return }
        // Only Karaoke makes the automatic Lyrics pane an explicit choice.
        if viewer.playerSection != .lyrics { viewer.playerSection = .lyrics }
        viewer.karaokeInColumn = inColumn
        showingKaraoke = true
    }

    private func visualizerTrack(in state: LyricsLoadState) -> TrackLyrics? {
        guard playback.isActive else { return nil }
        // Use the reader’s selected timing, not the original-only cover excerpt.
        let content = KaraokeContent(status: playback.nowPlayingStatus, offline: playback.isOfflinePlayback,
                                     cached: playback.offlineLyrics, lyrics: state)
        return content.visualizerTrack(video: playback.hasVideo || playback.isRoutedVideo, email: playback.isPlayingEmail)
    }

    private func visualizerButton(for track: TrackLyrics) -> some View {
        let item = playback.itemID
        return Button {
            guard !covered, viewer.surface == .nowPlaying, playback.itemID == item,
                  visualizerTrack(in: playback.lyrics.state) == track else { return }
            // Pin only the presenter through rotation, not the song or reader.
            viewer.karaokeInColumn = inColumn
            showingVisualizer = true
        } label: {
            ViewThatFits(in: .horizontal) {
                if showsVisualizerTitle {
                    Label("Visualizer", systemImage: "music.note.tv").labelStyle(.titleAndIcon).fixedSize()
                }
                Label("Visualizer", systemImage: "music.note.tv").labelStyle(.iconOnly)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .dynamicTypeSize(.large)
        .accessibilityLabel("Visualizer")
        .accessibilityHint("Opens CutVerse XL full screen without changing playback.")
        .accessibilityIdentifier("nowPlaying.visualizer")
        .accessibilityFocused($visualizerFocused)
        .accessibilityShowsLargeContentViewer { Label("Visualizer", systemImage: "music.note.tv") }
    }

    @ViewBuilder private var playlistOptions: some View {
        if let track = playback.playlistTrack {
            let item = playback.itemID
            PlaylistTrackActions(title: track.title) { destination in
                guard item == playback.itemID, viewer.surface == .nowPlaying else { return }
                let request = PlaylistTrackRequest(destination: destination, track: track)
                if inColumn {
                    guard showingOptions, pendingOption == nil, pendingPlaylist == nil else { return }
                    pendingPlaylist = request
                    showingOptions = false
                } else {
                    playlistRequest = request
                }
            }
            Divider()
        }
    }

    @ViewBuilder private var playerOptions: some View {
        if sections.contains(.queue) {
            Button("Up Next", systemImage: "list.bullet") {
                // A popover can finish dismissing after the same item fails.
                if sections.contains(.queue) { viewer.playerSection = .queue }
            }
        }
        LyricActivityAction(lyrics: playback.lyrics, liveLyrics: playback.liveLyrics, consent: $lyricActivityConsent)
        if let file = playback.fileForActions {
            ViewerFileTransferActions(file: file)
            Button("Get Info", systemImage: "info.circle") { viewer.infoFile = file }
        }
        Button("Close Player", systemImage: "xmark", role: .destructive) {
            playback.close()
            viewer.surface = nil
        }
        .accessibilityHint(playback.closePlayerHint)
    }

    private var optionPopover: some View {
        let item = playback.itemID
        let rows = VStack(alignment: .leading, spacing: 0) {
            // Capture the selected track now, but present only after dismissal.
            // Navigation and file commands still require the same current item.
            playlistOptions.buttonStyle(PlayerOptionRow { action in action() })
            playerOptions.buttonStyle(PlayerOptionRow { action in
                guard showingOptions, pendingOption == nil, playback.itemID == item else { return }
                pendingOption = PendingOption(itemID: item, fileID: playback.current?.id, invoke: action)
                showingOptions = false
            })
        }
        .padding(.vertical, 6)
        return ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }
        }
        .frame(width: dynamicTypeSize.isAccessibilitySize ? 316 : 264)
        .presentationCompactAdaptation(.popover)
        .onDisappear {
            let action = pendingOption
            pendingOption = nil
            if let pendingPlaylist {
                self.pendingPlaylist = nil
                if viewer.surface == .nowPlaying { playlistRequest = pendingPlaylist }
                return
            }
            guard let action, action.itemID == playback.itemID, action.fileID == playback.current?.id,
                  viewer.surface == .nowPlaying else { return }
            action.invoke()
        }
    }

    @ViewBuilder private func playerBody(in pane: GeometryProxy, lyrics: LyricsLoadState) -> some View {
        let audio = !playback.isPlayingEmail && !playback.hasVideo && playback.nowPlayingStatus != .inactive
        let layout = audio ? NowPlayingLandscapeLayout(pane: pane.size, accessibility: dynamicTypeSize.isAccessibilitySize) : nil
        let state = playback.isOfflinePlayback ? playback.offlineLyrics.map(LyricsLoadState.loaded) ?? .unavailable : lyrics
        let section = PlayerSection.resolve(choice: viewer.playerSection, available: sections,
                                            sideways: layout != nil, lyrics: state)
        if case .failed(let error) = playback.phase {
            PlaybackFailureView(failure: error)
                .frame(maxWidth: 560).padding(.horizontal, 24)
        } else if audio, let pinned = PinnedPlayerLayout(pane: pane.size, accessibility: dynamicTypeSize.isAccessibilitySize,
                                                       columns: layout) {
            singleColumnPlayer(section: section, layout: pinned)
        } else if section == .cover, layout?.fitsControls != true {
            stackedCover.frame(maxWidth: 560).padding(.horizontal, 24)
        } else if let layout, !layout.fitsReader, section != .cover {
            // Only panes too small for both columns need a shared scroll.
            // Limit the content, not the scroll view or its navigation edge effect.
            playerDocument(section: section, state: state, height: pane.size.height,
                           inset: max(24, (pane.size.width - 560) / 2))
        } else {
            ViewThatFits(in: .vertical) {
                playerAndPanel(section: section, layout: layout, bottom: pane.safeAreaInsets.bottom)
                if layout == nil { playerDocument(section: section, state: state, height: pane.size.height) }
            }
            .frame(maxWidth: layout == nil ? 560 : .infinity)
            .padding(.horizontal, layout == nil ? 24 : 0)
        }
    }

    /// Keep the reader/list in the same slot when the player turns. In the
    /// two-column arrangement the controls are first in reading order, but
    /// placed on the trailing side; only the leading slot changes with a tab.
    private func playerAndPanel(section: PlayerSection, layout: NowPlayingLandscapeLayout?, bottom: CGFloat) -> some View {
        let arrangement = layout == nil ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(ZStackLayout(alignment: .leading))
        return arrangement {
            Group {
                if let layout { sidewaysControls(layout, section: section) }
                else { playerControls(section: section, showSleeve: true) }
            }
            .frame(width: layout?.controlsWidth)
            .padding(.trailing, layout?.horizontalInset ?? 0)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityElement(children: .contain)
            .accessibilitySortPriority(1)

            GeometryReader { room in
                if let layout, section == .cover {
                    coverSleeve(side: layout.sleeve)
                        .padding(.leading, layout.accessibility ? 0 : layout.horizontalInset)
                } else {
                    // A manually revealed Back to Now stays in the safe area.
                    let readingManually = section == .lyrics && reading.anchor(for: playback.itemID) != nil
                    let extend = layout != nil && !readingManually && !voiceOver && !UIAccessibility.isSwitchControlRunning
                    let fade = extend && contrast != .increased && section != .lyrics
                    Group {
                        if section == .lyrics {
                            lyricsPanel(sideways: layout != nil)
                                .padding(.leading, layout?.horizontalInset ?? 0)
                                .padding(.top, layout == nil ? 0 : 3)
                        } else { PlayerQueue { EmptyView() } }
                    }
                    .safeAreaInset(edge: .top, spacing: 0) { PlaylistConfirmation() }
                    .contentMargins(.bottom, extend ? max(44, bottom) : nil, for: .scrollContent)
                    .scrollEdgeEffectHidden(layout != nil || section == .lyrics, for: .top)
                    .scrollEdgeEffectHidden(section == .lyrics, for: .bottom)
                    .frame(width: room.size.width, height: room.size.height + (extend ? bottom : 0), alignment: .topLeading)
                    // Clip vertically, leaving the marker and the outer half of the options target in the margin.
                    .padding(.horizontal, section == .lyrics ? 14 : 0)
                    .clipped()
                    .padding(.horizontal, section == .lyrics ? -14 : 0)
                    .overlay(alignment: .bottom) {
                        if fade {
                            let surface = NowPlayingPalette.surface(colorScheme)
                            LinearGradient(colors: [surface.opacity(0), surface], startPoint: .top, endPoint: .bottom)
                                .frame(height: 44).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                }
            }
            // A List's own ideal height must not decide whether to use a document.
            .frame(width: layout?.panelWidth)
            .frame(minHeight: layout == nil ? 196 : 0, idealHeight: 196, maxHeight: .infinity)
        }
        .frame(height: layout?.height)
        .padding(.top, layout == nil ? 12 : 0)
    }

    @ViewBuilder private func playerDocument(section: PlayerSection, state: LyricsLoadState, height: CGFloat, inset: CGFloat? = nil) -> some View {
        Group {
            if section == .queue {
                PlayerQueue { playerControls(section: section, showSleeve: inset == nil).padding(.top, 12) }
            } else {
                lyricsDocument(state: playback.isOfflinePlayback ? state : playback.nowPlayingStatus.visibleLyrics(state), paneHeight: height, showSleeve: inset == nil)
            }
        }
        .contentMargins(.horizontal, inset, for: .scrollContent)
        .safeAreaInset(edge: .top, spacing: 0) { PlaylistConfirmation() }
    }

    private var stackedCover: some View {
        ViewThatFits(in: .vertical) {
            if !dynamicTypeSize.isAccessibilitySize {
                coverLayout(minimum: 236, excerpt: true)
            }
            coverLayout(minimum: 128, excerpt: false)
            ScrollView {
                VStack(spacing: 20) {
                    largeCover.frame(height: dynamicTypeSize.isAccessibilitySize ? 144 : 180)
                    playerControls()
                }
                .padding(.vertical, 16)
            }
        }
    }

    /// Measure all text and controls at their natural height before assigning
    /// the remaining space to the picture. Never sacrifice type for a cue.
    private func coverLayout(minimum: CGFloat, excerpt: Bool) -> some View {
        VStack(spacing: 16) {
            largeCover.frame(minHeight: minimum, idealHeight: minimum, maxHeight: .infinity)
            playerControls()
            if excerpt && sections.contains(.lyrics) { CoverExcerpt(lyrics: playback.lyrics) }
        }
        .padding(.vertical, 14)
    }

    private var largeCover: some View {
        GeometryReader { geometry in
            let limit: CGFloat = sizeClass == .regular || inColumn ? 480 : 320
            let side = max(0, min(limit, geometry.size.width - 32, geometry.size.height))
            coverSleeve(side: side)
        }
    }

    private func coverSleeve(side: CGFloat) -> some View {
        MusicSleeve(image: playback.artwork, side: side, radius: 18, raised: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) { PlaylistConfirmation() }
    }

    private func lyricsDocument(state: LyricsLoadState, paneHeight: CGFloat, showSleeve: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 8) {
                    playerControls(section: .lyrics, showSleeve: showSleeve).id(PlayerScrollAnchor.controls)
                    lyricsPanel(sharesPlayerScroll: true, sideways: !showSleeve)
                        .environment(\.documentManuallyScrolling, documentScrollPhase == .interacting || documentScrollPhase == .decelerating)
                        .id(PlayerScrollAnchor.reader)
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
            }
            .padding(.horizontal, -14)
            .scrollEdgeEffectHidden(true, for: .vertical)
            .onAppear {
                let assistive = voiceOver || UIAccessibility.isSwitchControlRunning
                let saved = reading.anchor(for: playback.itemID)
                documentReveal.open(item: playback.itemID, blocked: assistive || saved != nil)
                if let saved, !assistive { proxy.scrollTo(saved, anchor: .top) }
                else if documentReveal.take(item: playback.itemID, state: state) {
                    proxy.scrollTo(PlayerScrollAnchor.reader, anchor: .top)
                }
            }
            .onChange(of: state) { _, latest in
                if voiceOver || UIAccessibility.isSwitchControlRunning || reading.anchor(for: playback.itemID) != nil {
                    documentReveal.cancel()
                }
                if documentReveal.take(item: playback.itemID, state: latest) {
                    proxy.scrollTo(PlayerScrollAnchor.reader, anchor: .top)
                }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting || phase == .decelerating { documentReveal.cancel() }
                documentScrollPhase = phase
            }
            .onDisappear { documentReveal.cancel(); documentScrollPhase = .idle }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Group {
                    if playback.isOfflinePlayback {
                        if let lyrics = playback.offlineLyrics {
                            LoadedLyricsPanel.DocumentTools(value: lyrics, proxy: proxy, scrollPhase: documentScrollPhase,
                                                           paneHeight: paneHeight, covered: covered)
                        }
                    } else {
                        LyricsPanel.DocumentTools(lyrics: playback.lyrics, proxy: proxy, scrollPhase: documentScrollPhase,
                                                  paneHeight: paneHeight, covered: covered)
                    }
                }
                .id(playback.itemID)
            }
            .onChange(of: playback.itemID) { _, _ in
                documentReveal.cancel()
                if !voiceOver && !UIAccessibility.isSwitchControlRunning { proxy.scrollTo(PlayerScrollAnchor.controls, anchor: .top) }
            }
        }
    }

    private enum PlayerScrollAnchor: Hashable { case controls, reader }

    private func lyricsPanel(sharesPlayerScroll: Bool = false, sideways: Bool) -> some View {
        Group {
            if playback.isOfflinePlayback {
                if let lyrics = playback.offlineLyrics {
                    // The cached route uses only the authorized local snapshot and its embedded words.
                    LyricsReader(value: lyrics, sharesPlayerScroll: sharesPlayerScroll,
                                 covered: covered, openKaraoke: openKaraoke)
                }
            } else if sideways, playback.reconnection == nil,
                      playback.nowPlayingStatus.visibleLyrics(playback.lyrics.state) == .idle {
                // The authorized lookup starts only after the track opens. Keep
                // its slot while the existing scrubber announces the track wait.
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Finding lyrics…").font(.subheadline).foregroundStyle(NowPlayingPalette.detail(colorScheme))
                }
                .padding(.vertical, 20)
            } else {
                LyricsPanel(lyrics: playback.lyrics, playbackStatus: playback.nowPlayingStatus,
                            sharesPlayerScroll: sharesPlayerScroll, covered: covered, openKaraoke: openKaraoke)
            }
        }
        .environment(\.sidewaysLyrics, sideways && !sharesPlayerScroll)
        .id(playback.itemID)
        .frame(maxWidth: 520, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Give the ordinary following reader an independent scroll view, just
    /// as in two columns. Switching sections replaces only the upper slot.
    private func singleColumnPlayer(section: PlayerSection, layout: PinnedPlayerLayout) -> some View {
        VStack(spacing: 0) {
            Group {
                switch section {
                case .cover:
                    coverSleeve(side: min(200, layout.width, max(0, layout.panelHeight - 24)))
                case .lyrics:
                    lyricsPanel(sideways: layout.height < 420)
                        .safeAreaInset(edge: .top, spacing: 0) { PlaylistConfirmation() }
                case .queue:
                    PlayerQueue { EmptyView() }
                        .safeAreaInset(edge: .top, spacing: 0) { PlaylistConfirmation() }
                }
            }
            .frame(width: layout.width, height: layout.panelHeight, alignment: .topLeading)
            .scrollEdgeEffectHidden(true, for: .vertical)
            .padding(.horizontal, section == .lyrics ? 14 : 0)
            .clipped().contentShape(Rectangle())
            .padding(.horizontal, section == .lyrics ? -14 : 0)

            Group {
                if layout.width >= 284 { PlaybackTransport(landscapeSpacing: layout.buttonSpacing) }
                else { PlaybackTransport(rows: .primary) }
            }
            .frame(width: layout.width, height: layout.transportHeight)
            .overlay(alignment: .top) { Divider() }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    trackSummary(titleLimit: nil)
                    PlaybackScrubber()
                    if layout.width >= 284 { auxiliaryControls }
                    else {
                        PlaybackTransport(rows: .secondary)
                        outputControl
                    }
                    sectionPicker(section)
                }
                .padding(.vertical, 8)
            }
            .frame(height: layout.detailsHeight)
            .scrollEdgeEffectHidden(true, for: .vertical)
            .scrollBounceBehavior(.basedOnSize)
            .clipped().contentShape(Rectangle())
        }
        .frame(width: layout.width, height: layout.height)
        .background(NowPlayingPalette.surface(colorScheme))
        .padding(.horizontal, section == .lyrics ? 14 : 0)
        .clipped()
        .padding(.horizontal, section == .lyrics ? -14 : 0)
    }

    @ViewBuilder private func sidewaysControls(_ layout: NowPlayingLandscapeLayout, section: PlayerSection) -> some View {
        if layout.accessibility {
            VStack(spacing: 0) {
                ScrollView {
                    LandscapeControlStack(columns: layout) {
                        trackSummary(titleLimit: nil).accessibilitySortPriority(3)
                        PlaybackScrubber().accessibilitySortPriority(1)
                        auxiliaryControls.accessibilitySortPriority(2)
                        sectionPicker(section).accessibilitySortPriority(-1)
                    }
                }
                // This is a separate viewport, never under the fixed buttons.
                .frame(height: layout.scrollHeight)
                .scrollEdgeEffectHidden(true, for: .vertical)
                .scrollBounceBehavior(.basedOnSize)
                .clipped()
                .contentShape(Rectangle())
                .overlay(alignment: .bottom) {
                    if contrast != .increased && !voiceOver && !UIAccessibility.isSwitchControlRunning {
                        let surface = NowPlayingPalette.surface(colorScheme)
                        LinearGradient(colors: [surface.opacity(0), surface], startPoint: .top, endPoint: .bottom)
                            .frame(height: 28).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                PlaybackTransport(landscapeSpacing: layout.buttonSpacing)
                    .frame(maxWidth: .infinity)
                    .frame(height: layout.transportHeight)
                    .background(NowPlayingPalette.surface(colorScheme))
                    .overlay(alignment: .top) { Divider() }
            }
        } else {
            let blocks = LandscapeControlStack(columns: layout) {
                HStack(alignment: .top, spacing: 14) {
                    trackSummary(titleLimit: 2, artistLimit: 1)
                    auxiliaryControls
                }
                .frame(minHeight: 52, alignment: .top)
                PlaybackScrubber(compactTimes: true)
                PlaybackTransport(landscapeSpacing: layout.buttonSpacing)
                sectionPicker(section)
            }
            // Only unusually tall text or an extra playback notice scrolls.
            ViewThatFits(in: .vertical) {
                blocks
                ScrollView { blocks }
                    .scrollEdgeEffectHidden(true, for: .top)
                    .scrollBounceBehavior(.basedOnSize)
                    .clipped()
            }
        }
    }

    @ViewBuilder private func sectionPicker(_ section: PlayerSection) -> some View {
        if sections.count > 1 {
            PlayerSectionPicker(sections: sections, selection: section)
        }
    }

    private func playerControls(section: PlayerSection = .cover, showSleeve: Bool = false) -> some View {
        VStack(spacing: 8) {
            identity(showSleeve: showSleeve)
            PlaybackScrubber()
            PlaybackTransport()
            sectionPicker(section)
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var spokenSource: String? {
        if playback.isOfflinePlayback { return String(localized: "Offline Playback") }
        guard let file = playback.current, !model.isTelegram(file.location) else { return nil }
        return model.title(for: file.location)
    }

    private func trackSummary(titleLimit: Int?, artistLimit: Int? = nil) -> some View {
        // A source is never an artist. Keep the distinct VoiceOver origin
        // announcement for other sources; omit the Telegram account entirely.
        let from = spokenSource.map { String(localized: "From \($0)") }
        let spoken = [playback.title, playback.artist, from].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: playback.title).font(.title2.bold()).lineLimit(titleLimit)
            if let artist = playback.artist, !artist.isEmpty {
                Text(verbatim: artist).font(.subheadline).lineLimit(artistLimit)
                    .foregroundStyle(NowPlayingPalette.detail(colorScheme))
            } else if playback.current?.telegramSource != nil {
                // Embedded tags can arrive after the listing and even after playback starts.
                Text(verbatim: " ").font(.subheadline).hidden()
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: spoken))
        .accessibilityValue(Text(verbatim: playback.trackStateLabel ?? ""))
    }

    private var compactSleeve: some View {
        MusicSleeve(image: playback.artwork, side: 84, radius: 16)
    }

    @ViewBuilder private func identity(showSleeve: Bool) -> some View {
        let summary = trackSummary(titleLimit: dynamicTypeSize.isAccessibilitySize ? nil : 3)
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 12) {
                if showSleeve || playback.multipleRoutes {
                    HStack(spacing: 14) {
                        if showSleeve { compactSleeve }
                        Spacer(minLength: 0)
                        outputControl
                    }
                }
                summary
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    if showSleeve { compactSleeve }
                    summary.frame(minWidth: 112, idealWidth: 112)
                    auxiliaryControls
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 14) {
                        if showSleeve { compactSleeve }
                        summary
                    }
                    auxiliaryControls
                }
            }
        }
    }

    @ViewBuilder private var outputControl: some View {
        if playback.multipleRoutes {
            // AVRoutePickerView supplies its own localized AirPlay button.
            RoutePicker().frame(width: 44, height: 44)
        }
    }

    private var auxiliaryControls: some View {
        HStack(spacing: 4) {
            PlaybackSpeedControl()
            if dynamicTypeSize.isAccessibilitySize, playback.multipleRoutes { Spacer(minLength: 0) }
            outputControl
        }
        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)
    }
}

/// The native scrubber is shared by Now Playing and its full-screen lyric reader.
/// Preview is local to each surface; only touch-up changes the player position.
struct PlaybackScrubber: View {
    var karaoke = false
    var compactTimes = false
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.posterTransportInk) private var posterTransportInk
    @Environment(KaraokeActivity.self) private var karaokeActivity: KaraokeActivity?
    @State private var scrubbing: (item: UUID, value: Double)?

    var body: some View {
        let ink = karaoke ? posterTransportInk : nil
        let total = playback.duration ?? 0
        let id = playback.itemID
        let preview = scrubbing?.item == id ? scrubbing?.value : nil
        let value = max(0, min(preview ?? playback.elapsed, total > 0 ? total : .greatestFiniteMagnitude))
        let adjustable = playback.canSeek && total > 0
        return VStack(spacing: 4) {
            if total > 0, total.isFinite {
                PlaybackPositionSlider(item: id, elapsed: playback.elapsed, total: total, karaoke: karaoke, ink: ink,
                                       activity: karaokeActivity) { item, target in
                    if item == playback.itemID { scrubbing = target.map { (item, $0) } }
                } commit: { item, target in
                    guard item == playback.itemID else { return }
                    scrubbing = nil
                    playback.seek(to: target)
                }
                .onDisappear {
                    if karaokeActivity?.tracking == id { karaokeActivity?.tracking = nil }
                    if scrubbing?.item == id { scrubbing = nil }
                }
                .id(id)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .disabled(!adjustable)
                .accessibilityLabel("Playback Position")
                .accessibilityValue(PlaybackSpeech.position(elapsed: value, duration: total))
                .modifier(PlaybackAdjustment(enabled: adjustable))
            } else {
                Capsule().fill(ink?.opacity(0.52) ?? Color.secondary.opacity(0.22)).frame(height: 3)
                    .frame(height: 44)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Playback Position")
                    .accessibilityValue(Text(verbatim: PlaybackText.time(value)))
            }
            PlaybackTimeRow(elapsed: value, total: total, wait: playback.nowPlayingStatus.wait, karaoke: karaoke,
                            reconnection: playback.reconnection)
                .foregroundStyle(ink ?? (karaoke ? KaraokePalette.next : NowPlayingPalette.detail(colorScheme)))
                // Keep the slider's full 44-point target; only the noninteractive
                // clock labels move into the space beneath its visible track.
                .padding(.top, compactTimes ? -8 : 0)
                .allowsHitTesting(!compactTimes)
            if playback.reconnection == nil && playback.phase == .ready && !playback.canSeek {
                Text("Seeking isn't available for this file.").font(.footnote)
                    .foregroundStyle(ink ?? NowPlayingPalette.detail(colorScheme))
            }
        }
    }
}

struct PlaybackTransport: View {
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.posterTransportInk) private var posterTransportInk
    var tracksOnly = false
    var landscapeSpacing: CGFloat?
    enum Rows { case both, primary, secondary }
    var rows: Rows = .both

    var body: some View {
        if tracksOnly {
            HStack(spacing: landscapeSpacing ?? 37) { previousControl; playControl; nextControl }
        } else if let landscapeSpacing {
            singleRow(spacing: landscapeSpacing)
        } else if dynamicTypeSize.isAccessibilitySize || rows != .both {
            twoRowTransport
        } else {
            ViewThatFits(in: .horizontal) {
                singleRow(spacing: 8)
                twoRowTransport
            }
        }
    }

    private func singleRow(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            backControl
            previousControl
            playControl
            nextControl
            forwardControl
        }
    }

    private var twoRowTransport: some View {
        VStack(spacing: 4) {
            if rows != .secondary {
                HStack(spacing: 18) { previousControl; playControl; nextControl }
            }
            if rows != .primary {
                HStack(spacing: 18) {
                    backControl
                    if dynamicTypeSize.isAccessibilitySize { PlaybackSpeedControl() }
                    forwardControl
                }
            }
        }
    }

    private var previousControl: some View {
        let target = PreviousTrackAction.resolve(canSeek: playback.canSeek,
                                                 elapsed: playback.elapsed, index: playback.index)
        return control("backward.fill", label: target == .restart ? Text("Restart Track") : Text("Previous"), size: 56) {
            playback.previous()
        }.disabled(target == .disabled)
    }

    private var playControl: some View {
        let label = tracksOnly ? (playback.showsPause ? Text("Pause") : Text("Play")) : playback.playActionLabel
        return control(playback.showsPause ? "pause.circle.fill" : "play.circle.fill", label: label, size: 64) {
            playback.togglePlayPause()
        }
        .disabled(!playback.canTogglePlayback)
    }

    private var nextControl: some View {
        control("forward.fill", label: Text("Next"), size: 56) { playback.next() }
            .disabled(!playback.hasNext)
    }

    private var backControl: some View {
        control("gobackward.15", label: Text("Back 15 Seconds"), size: 44) { playback.skip(by: -15) }
            .disabled(!playback.canSeek)
    }

    private var forwardControl: some View {
        control("goforward.15", label: Text("Forward 15 Seconds"), size: 44) { playback.skip(by: 15) }
            .disabled(!playback.canSeek)
    }

    private func control(_ symbol: String, label: Text, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if tracksOnly {
                KaraokeControls.icon(symbol, ink: posterTransportInk)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size == 64 ? 56 : (size == 56 ? 24 : 21), weight: .medium))
                    .foregroundStyle(size == 44 ? WharfColor.mutedForeground : Color.primary)
                    .frame(width: size, height: size)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct PlaybackSpeedControl: View {
    @EnvironmentObject private var playback: PlaybackController

    var body: some View {
        Menu {
            Picker("Playback Speed", selection: Binding(get: { playback.rate }, set: { playback.setRate($0) })) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { speed in
                    Text(PlaybackSpeech.rateLabel(speed)).tag(speed)
                }
            }
        } label: {
            Text(PlaybackSpeech.rateLabel(playback.rate))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 44)
                .foregroundStyle(Color.primary)
                .background(Color(.tertiarySystemFill), in: Capsule())
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Playback Speed")
        .accessibilityValue(PlaybackSpeech.rateValue(playback.rate))
    }
}

private struct PlaybackAdjustment: ViewModifier {
    @EnvironmentObject private var playback: PlaybackController
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityHint("Adjusts by 15 seconds.")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: playback.skip(by: 15)
                    case .decrement: playback.skip(by: -15)
                    @unknown default: break
                    }
                }
        } else {
            content
        }
    }
}

struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

// MARK: - Mini-player and Up Next

struct MiniPlayerBar: View {
    @EnvironmentObject private var playback: PlaybackController

    var body: some View {
        if playback.isRoutedVideo { VideoMiniBar() }
        else { MusicMiniBar() }
    }
}

private struct MusicMiniBar: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var type

    private func expand(_ section: PlayerSection? = nil) {
        // Reopening preserves a choice. Only a still-available shortcut changes it.
        if let section {
            guard playback.playerSections.contains(section) else { return }
            viewer.playerSection = section
        }
        viewer.present(.nowPlaying)
    }

    private var spokenTrack: String {
        [playback.title, playback.artist, playback.playerStateLabel]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var body: some View {
        Group {
            if type.isAccessibilitySize {
                VStack(spacing: 2) {
                    titleArea
                    HStack(spacing: 18) { buttons }
                }
                .padding(10)
            } else {
                HStack(spacing: 0) { titleArea; buttons }
                    .padding(.leading, 10).padding(.trailing, 4)
            }
        }
        .frame(minHeight: 64)
        .overlay(alignment: .bottom) {
            if let duration = playback.duration, duration > 0, duration.isFinite {
                let fraction = min(1, max(0, playback.elapsed / duration))
                Capsule().fill(.secondary.opacity(0.2)).frame(height: 3)
                    .overlay(alignment: .leading) {
                        GeometryReader { size in
                            Capsule().fill(WharfColor.accent).frame(width: size.size.width * fraction, height: 3)
                        }
                    }
                    .padding(.horizontal, 22).padding(.bottom, 2)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .dockSurface(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var titleArea: some View {
        Button { expand() } label: {
            HStack(spacing: 10) {
                MusicSleeve(image: playback.artwork, side: 44, radius: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: playback.title).font(.subheadline.weight(.semibold))
                        .lineLimit(type.isAccessibilitySize ? 2 : 1).truncationMode(.tail)
                    if case .failed = playback.phase, let state = playback.playerStateLabel {
                        Label(state, systemImage: "exclamationmark.triangle.fill")
                            .labelStyle(.titleAndIcon)
                            .font(.caption.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let recovery = playback.reconnection, let wait = recovery.wait {
                        HStack(spacing: 4) {
                            if recovery.showsSpinner { ProgressView().controlSize(.mini) }
                            ViewThatFits(in: .horizontal) {
                                if recovery.shorterWait != nil { Text(verbatim: wait).fixedSize() }
                                Text(verbatim: recovery.shorterWait ?? wait)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.caption)
                            .multilineTextAlignment(.leading)
                        }
                        .foregroundStyle(WharfColor.mutedForeground)
                        .accessibilityHidden(true)
                    } else if playback.nowPlayingStatus == .opening || playback.nowPlayingStatus == .buffering {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text(playback.phase == .loading ? "Loading…" : "Buffering…").font(.caption).lineLimit(1)
                        }
                        .foregroundStyle(WharfColor.mutedForeground)
                    } else if let artist = playback.artist, !artist.isEmpty {
                        Text(verbatim: artist).font(.caption).foregroundStyle(WharfColor.mutedForeground)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.vertical, !type.isAccessibilitySize && playback.reconnection?.wait != nil ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open Now Playing")
        .accessibilityValue(Text(verbatim: spokenTrack))
    }

    @ViewBuilder private var buttons: some View {
        if playback.nowPlayingStatus != .inactive {
            Button { playback.togglePlayPause() } label: {
                glyph(playback.showsPause ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.plain)
            .disabled(!playback.canTogglePlayback)
            .accessibilityLabel(playback.playActionLabel)
        }
        Button { playback.next() } label: { glyph("forward.fill") }
            .buttonStyle(.plain)
            .disabled(!playback.hasNext)
            .accessibilityLabel("Next")
        Menu {
            if playback.playerSections.contains(.queue) {
                Button("Up Next", systemImage: "list.bullet") { expand(.queue) }
            }
            Button("Close Player", systemImage: "xmark", role: .destructive) { playback.close() }
                .accessibilityHint(playback.closePlayerHint)
        } label: { glyph("ellipsis").foregroundStyle(Color.primary) }
        .accessibilityLabel("Player Options")
        .id(playback.playerSections.contains(.queue))
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 19, weight: .semibold))
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

/// Video retains the independent queue presentation and PiP lifecycle.
private struct VideoMiniBar: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @State private var showQueue = false

    var body: some View {
        let name = playback.title
        let isInPiP = playback.videoPresentation?.pictureInPicture.isContinuing == true
        let itemID = playback.itemID
        HStack(spacing: 12) {
            Button { viewer.present(playback.isRoutedVideo ? .video : .nowPlaying) } label: {
                HStack(spacing: 12) {
                    Group {
                        if let artwork = playback.artwork {
                            Image(uiImage: artwork).resizable().scaledToFill()
                                .frame(width: 32, height: 32)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            WharfArtworkPlaceholder(systemImage: playback.isRoutedVideo ? "film" : "music.note", side: 32, radius: 6)
                        }
                    }
                    Text(playback.title).font(.subheadline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                // The bar is 52 pt tall; the button fills 44 of it, not just the 32 pt artwork.
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isInPiP)
            .accessibilityLabel(isInPiP ? "Picture in Picture, \(playback.title)" : "Now Playing, \(playback.title)")
            Button { playback.togglePlayPause() } label: {
                // The plain style hit-tests only the glyph; the whole 44 pt square is the target.
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill").font(.title3).frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(playback.phase != .ready)
            .accessibilityLabel(playback.isPlaying ? "Pause \(name)" : "Play \(name)")
            Menu {
                if !isInPiP && !playback.isOfflinePlayback { Button("Up Next", systemImage: "list.bullet") { showQueue = true } }
                if playback.videoPresentation != nil {
                    Button("Stop Playback", systemImage: "stop.fill", role: .destructive) { viewer.closeVideo(for: itemID) }
                } else {
                    Button("Close Player", systemImage: "xmark", role: .destructive) { playback.close() }
                }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(Color.primary).frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Player Options")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: 52)
        // Glass; opaque with a separator edge under Increase Contrast or Reduce Transparency.
        .dockSurface(Capsule())
        // Like system bars: capped text size, long-press shows the large content viewer.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityShowsLargeContentViewer()
        .sheet(isPresented: playback.queueSheet($showQueue)) { NavigationStack { UpNextView() } }
    }
}

extension View {
    /// Keeps one mini-player above the browser toolbar. It's a safe-area
    /// inset, so the last file row scrolls clear of it.
    func miniPlayerInset() -> some View { modifier(MiniPlayerInset()) }
}

private struct MiniPlayerInset: ViewModifier {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            // A floating video can be stopped here without opening its viewer.
            if playback.isActive && viewer.surface == nil {
                MiniPlayerBar().padding(.horizontal, 20).padding(.bottom, 8)
            }
        }
    }
}

private extension PlaybackController {
    // There are no offline queue entries. Dismiss a previously open browser
    // queue too if the source changes while that sheet is being presented.
    func queueSheet(_ presented: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { !self.isOfflinePlayback && presented.wrappedValue }, set: { presented.wrappedValue = $0 })
    }
}

struct UpNextView: View {
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if playback.current != nil {
                Section("Now Playing") {
                    Label(playback.title, systemImage: playback.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                }
            }
            Section("Up Next") {
                if playback.upNext.isEmpty {
                    Text("Nothing else is queued.").foregroundStyle(WharfColor.mutedForeground)
                }
                ForEach(playback.upNext) { file in
                    Button { playback.jump(to: file) } label: {
                        QueueTrackLabel(file: file)
                    }
                }
                .onDelete { playback.removeUpNext(at: $0) }
                .onMove { playback.moveUpNext(from: $0, to: $1) }
            }
        }
        .navigationTitle("Up Next")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
    }
}

/// Use saved or previously discovered tags. Verifying a playlist occurrence
/// does not read embedded tags or request metadata from a connection.
private struct QueueTrackLabel: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var playback: PlaybackController
    let file: FileRef
    @State private var cached: (lookup: PlayerQueueLookup, title: String)?

    private var isAudio: Bool { ViewerRouter.route(for: file.name) == .audio }

    var body: some View {
        if let saved = playback.playlistQueueLabel(for: file) {
            // A video can be inserted ahead of the remaining playlist songs.
            Label {
                VStack(alignment: .leading) {
                    Text(verbatim: saved.title)
                    if let artist = saved.artist { Text(verbatim: artist).font(.subheadline).foregroundStyle(.secondary) }
                }
            } icon: { Image(systemName: "waveform") }
            .foregroundStyle(.primary)
        } else {
            listingLabel
        }
    }

    private var listingLabel: some View {
        let lookup = PlayerQueueLookup(file: file, model: model)
        let cachedTitle = lookup?.telegramPeek(in: model, includeImage: false, playback: playback)?.title
            ?? (cached?.lookup == lookup ? cached?.title : nil)
        return Label(isAudio ? MusicTitle.display(metadata: cachedTitle, filename: file.name) : file.name,
                     systemImage: isAudio ? "waveform" : "film")
            .foregroundStyle(.primary)
            .task(id: file.id) {
                cached = nil
                guard let lookup, lookup.source.session == nil, !Task.isCancelled else { return }
                let title = await Task.detached { () -> String? in
                    guard lookup.file.musicScope?.isCurrent != false else { return nil }
                    return MediaDetailsCache.shared.details(for: lookup.file.musicCacheKey, touch: false)?.title
                }.value
                guard let title, !Task.isCancelled, lookup == PlayerQueueLookup(file: file, model: model) else { return }
                cached = (lookup, title)
            }
    }
}
