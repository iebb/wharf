import AVKit
import SwiftUI

// MARK: - Video

struct PlayerViewControllerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        // PlaybackController publishes Now Playing for the whole queue.
        controller.updatesNowPlayingInfoCenter = false
        controller.allowsPictureInPicturePlayback = false
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = UIColor(red: 8 / 255, green: 11 / 255, blue: 16 / 255, alpha: 1)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}

struct VideoViewerScreen: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    /// Full screen on iPhone; false when replacing the iPad file list.
    let presented: Bool
    @State private var showQueue = false

    var body: some View {
        // In the iPad column a bar fill would span under the floating sidebar
        // too; there it's clear (still with white ink) and the surround
        // behind the bar darkens only the pane.
        ViewerChrome(title: playback.current?.name ?? "", inColumn: false, barBackground: presented ? WharfColor.playerSurround : .clear) {
            viewer.closeSurface()
        } actions: {
            if let file = playback.current {
                Button { viewer.share(file) } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
                FileActionsMenu(file: file, showQueue: { showQueue = true }, showsShare: false)
            }
        } content: {
            ZStack {
                // In the iPad column the sidebar floats over the detail's leading
                // inset; a surround reaching under it would grey the sidebar.
                WharfColor.playerSurround.ignoresSafeArea(edges: presented ? .all : .vertical)
                switch playback.phase {
                case .ready:
                    PlayerViewControllerView(player: playback.player).ignoresSafeArea(edges: presented ? .bottom : [])
                case .loading:
                    ProgressView("Loading…").tint(.white).foregroundStyle(.white)
                case .failed(let failure):
                    PlaybackFailureView(failure: failure)
                case .idle:
                    EmptyView()
                }
            }
        }
        .sheet(isPresented: $showQueue) { NavigationStack { UpNextView() } }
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
    let file: FileRef
    var showQueue: (() -> Void)? = nil
    var showsShare = true

    var body: some View {
        Menu {
            if let showQueue { Button("Up Next", systemImage: "list.bullet", action: showQueue) }
            if showsShare { Button("Share", systemImage: "square.and.arrow.up") { viewer.share(file) } }
            Button("Copy To…", systemImage: "doc.on.doc") { viewer.copy(file) }
            Button("Get Info", systemImage: "info.circle") { viewer.infoFile = file }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("More")
    }
}

struct PlaybackFailureView: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    let failure: PlaybackFailure

    var body: some View {
        let name = playback.current?.name ?? ""
        ContentUnavailableView {
            switch failure {
            case .unsupported: Label("Can't Play “\(name)”", systemImage: "exclamationmark.circle")
            case .read: Label("Couldn't Read “\(name)”", systemImage: "exclamationmark.circle")
            }
        } description: {
            switch failure {
            case .unsupported:
                Text("This file's format isn't supported.")
            case .read(let code):
                VStack(spacing: 6) {
                    Text(PlaybackText.readMessage(code: code))
                    if playback.elapsed > 0 { Text("Stopped at \(PlaybackText.time(playback.elapsed))") }
                }
            }
        } actions: {
            if let file = playback.current {
                switch failure {
                case .unsupported:
                    Button("Copy To…") { viewer.copy(file) }.frame(minHeight: 44)
                case .read:
                    Button("Try Again") { playback.retry() }.buttonStyle(.borderedProminent).frame(minHeight: 44)
                }
                if playback.hasNext { Button("Skip to Next File") { playback.next() }.frame(minHeight: 44) }
                Button("Cancel", role: .cancel) {
                    playback.close()
                    viewer.surface = nil
                }
                .frame(minHeight: 44)
            }
        }
    }
}

// MARK: - Audio

struct NowPlayingView: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var model: AppModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var inColumn = false
    @State private var scrubbing: Double?
    @State private var showQueue = false
    @State private var showLyrics = false

    var body: some View {
        ViewerChrome(title: String(localized: "Now Playing"), inColumn: inColumn) {
            viewer.surface = nil
        } actions: {
            if let file = playback.current {
                Button { viewer.share(file) } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
            }
            Menu {
                Button("Up Next", systemImage: "list.bullet") { showQueue = true }
                // Audio that is ready to play only; video never gets a lyrics lookup.
                if playback.phase == .ready && !playback.hasVideo {
                    Button("Lyrics", systemImage: "quote.bubble") { showLyrics = true }
                }
                if let file = playback.current {
                    Button("Copy To…", systemImage: "doc.on.doc") { viewer.copy(file) }
                    Button("Get Info", systemImage: "info.circle") { viewer.infoFile = file }
                }
                Button("Close Player", systemImage: "xmark", role: .destructive) {
                    playback.close()
                    viewer.surface = nil
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel("More")
        } content: {
            ScrollView {
                VStack(spacing: 20) {
                    artworkView
                    VStack(spacing: 4) {
                        Text(playback.title).font(.title.weight(.semibold))
                            .multilineTextAlignment(.center).lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                        if let source = sourceLine { Text(source).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true) }
                    }
                    switch playback.phase {
                    case .failed(let failure): PlaybackFailureView(failure: failure)
                    case .loading: ProgressView("Loading…")
                    default: EmptyView()
                    }
                    scrubber
                    transport
                    if !dynamicTypeSize.isAccessibilitySize { secondaryControls }
                    else if playback.multipleRoutes {
                        RoutePicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay")
                    }
                }
                .padding(20)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $showQueue) { NavigationStack { UpNextView() } }
        .sheet(isPresented: $showLyrics) { LyricsSheet(lyrics: playback.lyrics) }
        .presentationDetents([.large])
        .viewerActions(.nowPlaying)
    }

    private var sourceLine: String? {
        let location = playback.current.map { model.title(for: $0.location) }
        if let artist = playback.artist, let location { return "\(artist) · \(location)" }
        return playback.artist ?? location
    }

    private var artworkView: some View {
        let normalSide: CGFloat = sizeClass == .regular ? 320 : 235
        let side = dynamicTypeSize.isAccessibilitySize ? max(120, normalSide * 0.5) : normalSide
        return Group {
            if let artwork = playback.artwork {
                Image(uiImage: artwork).resizable().scaledToFill()
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: 72, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.secondarySystemBackground))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 16))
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
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
            if playback.phase == .ready && !playback.seekable {
                Text("Seeking isn't available for this file.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var transport: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 16) {
                HStack(spacing: 24) {
                    previousControl
                    playControl
                    nextControl
                }
                HStack(spacing: 24) {
                    backControl
                    speedControl
                    forwardControl
                }
            }
            // Limit only the control glyphs. Titles, source and times keep
            // the user's full text size, and scroll rather than compress.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        } else {
            HStack(spacing: 12) {
                backControl
                previousControl
                playControl
                nextControl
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

    private var secondaryControls: some View {
        HStack(spacing: 20) {
            speedControl
            // Only when there is somewhere else to play; no dead AirPlay control.
            if playback.multipleRoutes {
                RoutePicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay")
            }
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
    @EnvironmentObject private var viewer: ViewerCenter
    @State private var showQueue = false

    var body: some View {
        let name = playback.title
        HStack(spacing: 12) {
            Button { viewer.present(playback.hasVideo ? .video : .nowPlaying) } label: {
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
            .accessibilityLabel("Now Playing, \(playback.title)")
            Button { playback.togglePlayPause() } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill").font(.title3).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(playback.phase != .ready)
            .accessibilityLabel(playback.isPlaying ? "Pause \(name)" : "Play \(name)")
            Menu {
                Button("Up Next", systemImage: "list.bullet") { showQueue = true }
                Button("Close Player", systemImage: "xmark", role: .destructive) { playback.close() }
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
        .sheet(isPresented: $showQueue) { NavigationStack { UpNextView() } }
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
            // Closing the video player stops playback, so video is only active
            // here when the queue moved on to it from audio.
            if playback.isActive && viewer.surface == nil {
                MiniPlayerBar().padding(.horizontal, 20).padding(.bottom, 8)
            }
        }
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
