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
        // In the iPad column a bar fill would span under the floating sidebar
        // too; there it's clear (still with white ink) and the surround
        // behind the bar darkens only the pane.
        ViewerChrome(title: playback.currentName ?? "", inColumn: false, barBackground: presented ? WharfColor.playerSurround : .clear) {
            viewer.closeVideo(for: itemID)
        } actions: {
            if let file = playback.current {
                Button { viewer.share(file) } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
                FileActionsMenu(file: file, showQueue: { showQueue = true }, showsShare: false, videoItemID: itemID)
            } else if playback.isOfflinePlayback {
                FileActionsMenu(file: nil, videoItemID: itemID)
            }
        } content: {
            ZStack {
                // In the iPad column the sidebar floats over the detail's leading
                // inset; a surround reaching under it would grey the sidebar.
                WharfColor.playerSurround.ignoresSafeArea(edges: presented ? .all : .vertical)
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
        }
        .sheet(isPresented: playback.queueSheet($showQueue)) { NavigationStack { UpNextView() } }
        .environment(\.colorScheme, .dark)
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
    let done: () -> Void
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    var body: some View {
        if inColumn {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button("Done", action: done).frame(minHeight: 44)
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
                        ToolbarItem(placement: .topBarLeading) { Button("Done", action: done) }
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
    let failure: PlaybackFailure

    var body: some View {
        let name = playback.currentName ?? ""
        ContentUnavailableView {
            switch failure {
            case .unsupported: Label("Can't Play “\(name)”", systemImage: "exclamationmark.circle")
            case .cacheMissing: Label("No Longer Cached", systemImage: "exclamationmark.circle")
            case .read: Label("Couldn't Read “\(name)”", systemImage: "exclamationmark.circle")
            }
        } description: {
            switch failure {
            case .unsupported:
                Text("This file's format isn't supported.")
            case .cacheMissing:
                Text("This item isn’t available offline. To play it offline again, reconnect and cache it from its original location.")
            case .read(let code):
                VStack(spacing: 6) {
                    Text(playback.isOfflinePlayback ? PlaybackText.cachedReadMessage() : PlaybackText.readMessage(code: code))
                    if playback.elapsed > 0 { Text("Stopped at \(PlaybackText.time(playback.elapsed))") }
                }
            }
        } actions: {
            if failure == .unsupported, let file = playback.current {
                if viewer.canDownload(from: file.location) {
                    Button("Download…", systemImage: "arrow.down.to.line") { viewer.download(file) }.frame(minHeight: 44)
                }
                Button("Copy To…") { viewer.copy(file) }.frame(minHeight: 44)
            }
            if case .read = failure {
                Button("Try Again") { playback.retry() }.buttonStyle(.borderedProminent).frame(minHeight: 44)
            }
            if playback.hasNext { Button("Skip to Next File") { playback.next() }.frame(minHeight: 44) }
            if failure == .cacheMissing {
                Button("OK", action: close).frame(minHeight: 44)
            } else {
                Button("Cancel", role: .cancel, action: close).frame(minHeight: 44)
            }
        }
    }

    private func close() {
        playback.close()
        viewer.surface = nil
    }
}

// MARK: - Audio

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

struct NowPlayingView: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var model: AppModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    var inColumn = false
    @State private var scrubbing: Double?
    @State private var showQueue = false
    @State private var documentScrollPhase = ScrollPhase.idle
    private var showLyrics: Bool { viewer.nowPlayingShowsLyrics }
    private var canToggleLyrics: Bool {
        playback.phase == .ready && !playback.hasVideo && (!playback.isOfflinePlayback || playback.offlineLyrics != nil)
    }

    private var isReading: Bool {
        if playback.isOfflinePlayback { return showLyrics && canToggleLyrics }
        return showLyrics && !playback.hasVideo && (playback.phase == .ready || playback.phase == .loading)
    }

    var body: some View {
        ViewerChrome(title: String(localized: "Now Playing"), inColumn: inColumn) {
            viewer.surface = nil
        } actions: {
            if let file = playback.current {
                Button { viewer.share(file) } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
            }
            Menu {
                if !playback.isOfflinePlayback { Button("Up Next", systemImage: "list.bullet") { showQueue = true } }
                if let file = playback.current {
                    ViewerFileTransferActions(file: file)
                    Button("Get Info", systemImage: "info.circle") { viewer.infoFile = file }
                }
                Button("Close Player", systemImage: "xmark", role: .destructive) {
                    playback.close()
                    viewer.surface = nil
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel("More")
        } content: {
            ViewThatFits(in: .vertical) {
                pinnedPlayer
                scrollingPlayer
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { NowPlayingPalette.surface(colorScheme).ignoresSafeArea() }
        }
        .sheet(isPresented: playback.queueSheet($showQueue)) { NavigationStack { UpNextView() } }
        .presentationDetents([.large])
        .presentationBackground(NowPlayingPalette.surface(colorScheme))
        .viewerActions(.nowPlaying)
    }

    private var sourceLine: String? {
        let location = playback.isOfflinePlayback
            ? String(localized: "Offline Playback")
            : playback.current.map { model.title(for: $0.location) }
        if let artist = playback.artist, let location { return "\(artist) · \(location)" }
        return playback.artist ?? location
    }

    private var pinnedPlayer: some View {
        VStack(spacing: 16) {
            GeometryReader { geometry in
                if isReading {
                    lyricsPanel()
                } else {
                    let side = min(coverLimit, geometry.size.width, geometry.size.height)
                    if side > 0 {
                        artworkView(side: side, radius: 16, iconSize: min(72, side * 0.38))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            // Measure the same minimum media slot in every mode; if it and the
            // full controls don't fit, ViewThatFits switches to one scroll view.
            .frame(minHeight: 160, idealHeight: 160, maxHeight: .infinity)
            playerControls
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 20)
    }

    private var scrollingPlayer: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    // In the single-scroll fallback, don't put a whole song
                    // between the top of the screen and the playback controls.
                    playerControls.id(PlayerScrollAnchor.controls)
                    if isReading {
                        lyricsPanel(sharesPlayerScroll: true)
                    } else {
                        GeometryReader { geometry in
                            let side = min(coverLimit, geometry.size.width, geometry.size.height)
                            artworkView(side: side, radius: 16, iconSize: min(72, side * 0.38))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(height: dynamicTypeSize.isAccessibilitySize ? 120 : 144)
                    }
                }
                .padding(.vertical, 20)
            }
            .onScrollPhaseChange { _, phase in documentScrollPhase = phase }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isReading && !playback.isOfflinePlayback {
                    LyricsPanel.DocumentTools(lyrics: playback.lyrics, proxy: proxy, scrollPhase: documentScrollPhase)
                        .id(playback.itemID)
                }
            }
            .onChange(of: playback.itemID) { _, _ in
                if isReading && !voiceOver { proxy.scrollTo(PlayerScrollAnchor.controls, anchor: .top) }
            }
        }
    }

    private enum PlayerScrollAnchor: Hashable { case controls }

    private func lyricsPanel(sharesPlayerScroll: Bool = false) -> some View {
        Group {
            if playback.isOfflinePlayback {
                if let lyrics = playback.offlineLyrics {
                    OfflineLyricsPanel(lyrics: lyrics, sharesPlayerScroll: sharesPlayerScroll)
                }
            } else {
                LyricsPanel(lyrics: playback.lyrics, sharesPlayerScroll: sharesPlayerScroll)
            }
        }
        .id(playback.itemID)
        .frame(maxWidth: 520, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var playerControls: some View {
        VStack(spacing: 16) {
            identity
            switch playback.phase {
            case .failed(let failure): PlaybackFailureView(failure: failure)
            case .loading: ProgressView("Loading…")
            default: EmptyView()
            }
            scrubber
            transport
            secondaryControls
        }
        .frame(maxWidth: .infinity)
    }

    private var identity: some View {
        HStack(spacing: 12) {
            // Reserve the same width in both modes so long titles wrap the same
            // way and changing modes does not move the position or transport.
            if isReading {
                artworkView(side: 48, radius: 8, iconSize: 22)
            } else {
                Color.clear.frame(width: 48, height: 48).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(playback.title).font(.headline.weight(.semibold))
                if let source = sourceLine {
                    Text(source).font(.footnote).foregroundStyle(NowPlayingPalette.detail(colorScheme))
                }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var coverLimit: CGFloat { sizeClass == .regular ? 320 : 235 }

    private func artworkView(side: CGFloat, radius: CGFloat, iconSize: CGFloat) -> some View {
        Group {
            if let artwork = playback.artwork {
                Image(uiImage: artwork).resizable().scaledToFill()
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: iconSize))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.secondarySystemBackground))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: radius))
        .accessibilityHidden(true)
    }

    private var scrubber: some View {
        let total = playback.duration ?? 0
        let value = scrubbing ?? playback.elapsed
        return VStack(spacing: 4) {
            Slider(
                value: Binding(get: { min(value, max(total, 0.01)) }, set: { scrubbing = $0 }),
                in: 0...max(total, 0.01)
            ) { editing in
                if !editing, let target = scrubbing {
                    playback.seek(to: target)
                    scrubbing = nil
                }
            }
            .frame(minHeight: 44)
            .disabled(!playback.seekable || total <= 0)
            .accessibilityLabel("Playback Position")
            .accessibilityValue("\(PlaybackText.time(value)) of \(PlaybackText.time(total))")
            HStack {
                Text(PlaybackText.time(value))
                Spacer()
                if total > 0 { Text("-\(PlaybackText.time(total - value))") }
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(NowPlayingPalette.detail(colorScheme))
            .accessibilityHidden(true)
            if playback.phase == .ready && !playback.seekable {
                Text("Seeking isn't available for this file.").font(.footnote)
                    .foregroundStyle(NowPlayingPalette.detail(colorScheme))
            }
        }
    }

    @ViewBuilder
    private var transport: some View {
        if dynamicTypeSize.isAccessibilitySize {
            twoRowTransport
                // Titles, source and times keep the user's full text size.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    backControl
                    previousControl
                    playControl
                    nextControl
                    forwardControl
                }
                twoRowTransport
            }
        }
    }

    private var twoRowTransport: some View {
        VStack(spacing: 16) {
            HStack(spacing: 24) {
                previousControl
                playControl
                nextControl
            }
            HStack(spacing: 24) {
                backControl
                if dynamicTypeSize.isAccessibilitySize { speedControl }
                forwardControl
            }
        }
    }

    private var previousControl: some View {
        control("backward.fill", label: "Previous", size: 44) { playback.previous() }
    }

    private var playControl: some View {
        let name = playback.title
        return control(playback.isPlaying ? "pause.fill" : "play.fill", label: playback.isPlaying ? "Pause \(name)" : "Play \(name)", size: 64) {
            playback.togglePlayPause()
        }
        .disabled(playback.phase != .ready)
    }

    private var nextControl: some View {
        control("forward.fill", label: "Next", size: 44) { playback.next() }
            .disabled(!playback.hasNext)
    }

    private var backControl: some View {
        control("gobackward.15", label: "Back 15 Seconds", size: 44) { playback.skip(by: -15) }
            .disabled(!playback.seekable)
    }

    private var forwardControl: some View {
        control("goforward.15", label: "Forward 15 Seconds", size: 44) { playback.skip(by: 15) }
            .disabled(!playback.seekable)
    }

    private func control(_ symbol: String, label: LocalizedStringKey, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(size > 44 ? .largeTitle : .title2)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var speedControl: some View {
        Menu {
            Picker("Playback Speed", selection: Binding(get: { playback.rate }, set: { playback.setRate($0) })) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { speed in
                    Text(speed.formatted(.number.precision(.fractionLength(0...2))) + "×").tag(speed)
                }
            }
        } label: {
            Label("Playback Speed", systemImage: "gauge.with.dots.needle.67percent")
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Playback Speed")
    }

    private var lyricsToggle: some View {
        let accent = MediaColor.accent(colorScheme)
        return Button {
            viewer.nowPlayingShowsLyrics.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text("Lyrics")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .foregroundStyle(showLyrics ? accent : Color.primary)
            .background(showLyrics ? accent.opacity(0.14) : Color(.secondarySystemBackground), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(showLyrics ? [.isSelected] : [])
    }

    @ViewBuilder
    private var secondaryControls: some View {
        if canToggleLyrics || !dynamicTypeSize.isAccessibilitySize || playback.multipleRoutes {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    if canToggleLyrics { lyricsToggle }
                    if !dynamicTypeSize.isAccessibilitySize || playback.multipleRoutes { auxiliaryControls }
                }
                VStack(spacing: 8) {
                    if canToggleLyrics { lyricsToggle }
                    if !dynamicTypeSize.isAccessibilitySize || playback.multipleRoutes { auxiliaryControls }
                }
            }
        }
    }

    private var auxiliaryControls: some View {
        HStack(spacing: 16) {
            if !dynamicTypeSize.isAccessibilitySize { speedControl }
            // Only when there is somewhere else to play; no dead AirPlay control.
            if playback.multipleRoutes {
                RoutePicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay")
            }
        }
    }
}

/// The network-capable lyrics coordinator is never started for a cached item.
/// Render only lyrics already embedded in the lease-backed asset.
private struct OfflineLyricsPanel: View {
    @EnvironmentObject private var playback: PlaybackController
    let lyrics: TrackLyrics
    let sharesPlayerScroll: Bool

    var body: some View {
        if sharesPlayerScroll {
            lines
        } else {
            ScrollView { lines }
        }
    }

    private var lines: some View {
        let activeID = lyrics.activeLine(at: playback.elapsed)?.id
        return LazyVStack(alignment: .leading, spacing: 8) {
            Text(lyrics.source).font(.footnote).foregroundStyle(.secondary)
            ForEach(lyrics.lines) { line in
                if !line.text.isEmpty {
                    if let time = line.time, playback.seekable {
                        Button { playback.seek(to: time, exact: true) } label: {
                            Text(line.text).fontWeight(activeID == line.id ? .semibold : .regular)
                                .frame(minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(activeID == line.id ? [.isSelected] : [])
                    } else {
                        Text(line.text)
                    }
                }
            }
        }
        .multilineTextAlignment(.leading)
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
                        } else {
                            Image(systemName: "waveform").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    Text(playback.title).font(.subheadline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isInPiP)
            .accessibilityLabel(isInPiP ? "Picture in Picture, \(playback.title)" : "Now Playing, \(playback.title)")
            Button { playback.togglePlayPause() } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill").font(.title3).frame(width: 44, height: 44)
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
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Player Options")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 48)
        .glassEffect(.regular, in: .capsule)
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
                    Text("Nothing else is queued.").foregroundStyle(.secondary)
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

/// Use tags already found by Music, when present. Looking at the queue never
/// opens a file or requests metadata from a connection.
private struct QueueTrackLabel: View {
    let file: FileRef
    @State private var cachedTitle: String?

    private var isAudio: Bool { ViewerRouter.route(for: file.name) == .audio }

    var body: some View {
        Label(isAudio ? MusicTitle.display(metadata: cachedTitle, filename: file.name) : file.name,
              systemImage: isAudio ? "waveform" : "film")
            .foregroundStyle(.primary)
            .task(id: file.id) {
                cachedTitle = nil
                guard isAudio else { return }
                let key = file.musicCacheKey
                let title = await Task.detached { MediaDetailsCache.shared.details(for: key, touch: false)?.title }.value
                guard !Task.isCancelled else { return }
                cachedTitle = title
            }
    }
}
