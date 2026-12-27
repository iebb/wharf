import WidgetKit
import SwiftUI

@main
struct WharfApp: App {
    @StateObject private var model: AppModel
    @StateObject private var playback: PlaybackController
    @StateObject private var viewer: ViewerCenter

    #if DEBUG && targetEnvironment(simulator)
    private static let moveFixture = ProcessInfo.processInfo.environment["WHARF_MOVE_FIXTURE"] == "1"
    #endif

    init() {
        #if DEBUG && targetEnvironment(simulator)
        if Self.moveFixture {
            // An isolated local selection, an offline destination and a legacy
            // failed removal. Neither listing nor transfer can reach a server.
            let model = AppModel(isolatedRoot: URL.temporaryDirectory.appending(path: UUID().uuidString))
            model.setIsolatedOffline(true)
            model.connections = [Connection(id: UUID(), name: "Offline Files", service: .smb, address: "", port: nil,
                                            user: "", share: "", startFolder: "", guest: true, usesPrivateKey: false,
                                            hostKey: "", fingerprint: "")]
            model.transferStart = { _ in throw EngineFailure(code: "offline", message: "", data: nil) }
            for name in ["One.txt", "Two.txt"] { try? Data(name.utf8).write(to: model.localRoot.appending(path: name)) }
            model.transfers = [TransferJob(id: "fixture", action: "move", name: "One.txt", source: .local, sourcePath: "One.txt",
                                          sourceLabel: "Device", destination: .local, destinationDirectory: "Archive",
                                          destinationName: "One.txt", destinationLabel: "Device", state: "failed", bytes: 7, total: 7,
                                          message: "", code: "source-delete", sourcePresent: true, destinationExists: true,
                                          newNames: [], replace: false)]
            let playback = PlaybackController(model: model)
            _model = StateObject(wrappedValue: model)
            _playback = StateObject(wrappedValue: playback)
            _viewer = StateObject(wrappedValue: ViewerCenter(model: model, playback: playback))
            return
        }
        if let sample = DebugPlaylistSample.launch {
            let model = sample.model()
            let playback = sample.playback(model: model)
            _model = StateObject(wrappedValue: model)
            _playback = StateObject(wrappedValue: playback)
            _viewer = StateObject(wrappedValue: ViewerCenter(model: model, playback: playback))
            return
        }
        if let sample = DebugSongSample.launch {
            let model = AppModel(isolatedRoot: URL.temporaryDirectory.appending(path: UUID().uuidString))
            let playback = sample.playback(model: model)
            _model = StateObject(wrappedValue: model)
            _playback = StateObject(wrappedValue: playback)
            _viewer = StateObject(wrappedValue: ViewerCenter(model: model, playback: playback))
            return
        }
        #endif
        LyricActivity.cleanUpAbandonedSessions()
        let model = AppModel()
        let playback = PlaybackController(model: model)
        _model = StateObject(wrappedValue: model)
        _playback = StateObject(wrappedValue: playback)
        _viewer = StateObject(wrappedValue: ViewerCenter(model: model, playback: playback))
    }

    @ViewBuilder private var root: some View {
        #if DEBUG && targetEnvironment(simulator)
        if Self.moveFixture {
            NavigationStack { FolderView(location: .local, path: "") }.viewerRoot()
        } else if let sample = DebugPlaylistSample.launch {
            DebugPlaylistRoot(sample: sample)
        } else if let sample = DebugSongSample.launch {
            Color.clear.tint(WharfColor.accent).viewerRoot()
                .task { try? await sample.open(model: model, viewer: viewer) }
        } else { RootView() }
        #else
        RootView()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            root
                .environmentObject(model)
                .environmentObject(playback)
                .environmentObject(viewer)
                #if DEBUG
                .modifier(SampleWidthModifier())
                .modifier(SampleShareHost())
                #endif
        }
    }
}

/// Only real locations have a LocationRef and can be transfer destinations.
enum HomeDestination: Hashable {
    case location(LocationRef)
    case media(MediaLibrary)
    case offlinePlayback

    var library: MediaLibrary? {
        if case .media(let library) = self { library } else { nil }
    }
}

/// The compact stack accepts this marker alongside its existing FolderRoutes.
struct OfflinePlaybackRoute: Hashable { }

/// One browser history for the compact stack and the split view's detail.
/// Keep actual pushes, including opaque provider routes, not a reconstruction
/// from the playing file (which can change while the browser is covered).
struct BrowserNavigation {
    private(set) var selected: HomeDestination?
    private(set) var location: LocationRef?
    var path = NavigationPath() {
        didSet {
            if path.isEmpty { selected = nil; location = nil }
            else if selected?.library != nil, path.count == 1 { location = nil }
        }
    }

    init(_ destination: HomeDestination? = nil, children: [FolderRoute] = []) {
        selected = destination
        switch destination {
        case .location(let place):
            location = place
            path = NavigationPath([FolderRoute(location: place, path: "")] + children)
        case .media(let library): path = NavigationPath([library])
        case .offlinePlayback: path = NavigationPath([OfflinePlaybackRoute()])
        case nil: break
        }
    }

    mutating func browse(_ route: FolderRoute, in library: MediaLibrary) {
        guard selected == .media(library), path.count == 1 else { return }
        location = route.location
        path.append(route)
    }

    mutating func invalidate(_ place: LocationRef, removed: Bool) {
        guard location == place else { return }
        if let library = selected?.library {
            // Don't connect to a replacement account on a library visit.
            self = BrowserNavigation(.media(library))
        } else {
            self = removed ? BrowserNavigation() : BrowserNavigation(.location(place))
        }
    }
}

/// A saved location ID can outlive the directory it points at. Don't reuse
/// the old listing, selection or confirmations if the binding changes.
struct BrowserBinding: Hashable {
    let location: LocationRef
    var connection: Connection?
    var bookmark: Data?
    var revision: UUID?

    @MainActor static func all(in model: AppModel) -> [LocationRef: BrowserBinding] {
        var result: [LocationRef: BrowserBinding] = [:]
        for var place in model.connections where place.service != .email && !place.service.isSampleFixture {
            let key = LocationRef.connection(place.id)
            place.name = "" // Renaming a connection does not change its root.
            result[key] = BrowserBinding(location: key, connection: place, revision: model.placeRevisions[key])
        }
        for folder in model.pickedFolders {
            let key = LocationRef.folder(folder.id)
            result[key] = BrowserBinding(location: key, bookmark: folder.bookmark, revision: model.placeRevisions[key])
        }
        return result
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appearance") private var appearance = "system"
    @State private var browser = BrowserNavigation()
    @State private var offlinePlayerReturn: OfflinePlaybackView.ReturnAnchor?
    @State private var mediaPlayerReturn: UUID?
    @State private var mediaQuery = ""
    /// Where the detail column's content starts, measured in the window: the
    /// sidebar's width when it sits beside the detail, about 0 when it's
    /// hidden (`.detailOnly`) or slid over it.
    @State private var detailLeading: CGFloat = 0
    @State private var columns: NavigationSplitViewVisibility = .automatic

    /// Whether the split view's sidebar is showing beside Home (spec §6.1,
    /// §6.13): Home then leaves Settings and Find a Location to the sidebar.
    private var sidebarBeside: Bool {
        HomeChrome.sidebarBeside(regularWidth: sizeClass == .regular, detailLeading: detailLeading)
    }

    private var sidebarHasMedia: Bool {
        // An explicitly revealed overlay can obscure only part of Home.
        // Unlike Settings/search, media entry points shouldn't show twice.
        sidebarBeside || columns == .all || columns == .doubleColumn
    }

    private func offlinePlayback(inlineTitle: Bool) -> some View {
        OfflinePlaybackView(store: model.offlinePlayback, inlineTitle: inlineTitle,
                            playerPresented: viewer.surface != nil, playerReturn: $offlinePlayerReturn) { id in
            try viewer.openOffline(id)
        }
    }

    private var presentsOfflineCacheIssue: Binding<Bool> {
        Binding(get: {
            OfflinePlaybackPilot.enabled && model.offlineCacheIssue != nil && (viewer.columnMode || viewer.surface == nil)
        }, set: { if !$0 { model.offlineCacheIssue = nil } })
    }

    private func homeStack(isPane: Bool, bindings: [LocationRef: BrowserBinding]) -> some View {
        NavigationStack(path: $browser.path) {
            LocationsView(isPane: isPane, sidebarBeside: sidebarBeside, sidebarHasMedia: sidebarHasMedia,
                          browser: $browser)
                .navigationDestination(for: FolderRoute.self) { route in
                    FolderView(location: route.location, path: route.path, libraryKind: browser.selected?.library?.kind)
                        .id(bindings[route.location] ?? BrowserBinding(location: route.location))
                        // The sidebar, not Back, changes places at a split-view root.
                        .navigationBarBackButtonHidden(isPane && route.path.isEmpty && browser.selected == .location(route.location))
                }
                .navigationDestination(for: MediaLibrary.self) { library in
                    MediaLibraryView(library: library, playerReturn: $mediaPlayerReturn, query: $mediaQuery) { route in
                        browser.browse(route, in: library)
                    }
                    .id(library)
                }
                .navigationDestination(for: OfflinePlaybackRoute.self) { _ in
                    if OfflinePlaybackPilot.enabled { offlinePlayback(inlineTitle: false) }
                }
        }
        .environment(\.pushFolder, PushFolderAction(stack: "browser") { browser.path.append($0) })
    }

    private var navigation: some View {
        let bindings = BrowserBinding.all(in: model)
        // Keep one presentation anchor for Karaoke and the playlist editor.
        // The root and its modal bindings must agree on the presenting player.
        let split = viewer.surface == .nowPlaying ? viewer.columnMode : sizeClass != .compact
        return ZStack {
            if !split {
                homeStack(isPane: false, bindings: bindings)
            } else {
                NavigationSplitView(columnVisibility: $columns) {
                    LocationsView(isSidebar: true, browser: $browser)
                        .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 360)
                } detail: {
                    if viewer.surface != nil {
                        ViewerColumn()
                    } else {
                        Group {
                            if OfflinePlaybackPilot.enabled, browser.selected == .offlinePlayback {
                                NavigationStack { offlinePlayback(inlineTitle: true) }
                            } else {
                                homeStack(isPane: true, bindings: bindings)
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.frame(in: .global).minX + proxy.safeAreaInsets.leading
                        } action: { detailLeading = $0 }
                    }
                }
                .navigationSplitViewStyle(.balanced)
                // Don't let a covered split view collapse its presenting detail.
                .environment(\.horizontalSizeClass, .regular)
            }
        }
    }

    var body: some View {
        navigation
        .tint(WharfColor.accent)
        .viewerRoot()
        .background { MediaLibraryPrivacy(libraryVisible: browser.selected?.library != nil) }
        .onContinueUserActivity(NSUserActivityTypeLiveActivity, perform: returnToLyrics)
        .overlay {
            // A separate host avoids replacing viewer, conflict, or folder alerts.
            // A compact modal viewer owns presentation until it closes.
            if OfflinePlaybackPilot.enabled {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .alert(Text(verbatim: model.offlineCacheIssue?.title ?? ""),
                           isPresented: presentsOfflineCacheIssue, presenting: model.offlineCacheIssue) { _ in
                        Button("OK", role: .cancel) { model.offlineCacheIssue = nil }
                    } message: { issue in
                        Text(verbatim: issue.message)
                    }
            }
        }
        .onChange(of: browser.path) { _, _ in viewer.cancelFetch() }
        .onChange(of: browser.selected?.library) { _, _ in
            mediaPlayerReturn = nil
            mediaQuery = ""
        }
        .onChange(of: BrowserBinding.all(in: model)) { old, current in
            for (location, previous) in old where current[location] != previous {
                viewer.forget(location)
                browser.invalidate(location, removed: current[location] == nil)
            }
        }
        .onChange(of: sizeClass, initial: true) { _, size in viewer.regularWidth = size == .regular }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            // UIKit posts this on the main thread before SwiftUI updates scenePhase.
            if OfflinePlaybackPilot.enabled { model.suspendOfflineFill() }
        }
        .onChange(of: emailRevisions, handleEmailRevisions)
        .onChange(of: sampleConnectionIDs) { old, current in
            for id in old.subtracting(current) { forgetConnectionRoute(id) }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background { model.musicCapture?.stop() }
            if phase == .active { model.reconcileCachedMusic() }
            if OfflinePlaybackPilot.enabled, phase == .background { model.suspendOfflineFill() }
            viewer.playback.updateScenePhase(phase)
            if OfflinePlaybackPilot.enabled, phase == .active { model.offlinePlayback.reconcile() }
            // Telegram sends Save to Wharf handed over.
            if phase == .active { Task { await ShareInbox.process(model) } }
        }
        .preferredColorScheme(scheme)
        // Polls now (saving launch recovery), then only while a job runs; a
        // job that starts or restarts wakes it again (AppModel).
        .task { model.startTransferPolling() }
    }

    private func returnToLyrics(_ intent: NSUserActivity) {
        let player = viewer.playback
        guard player.liveLyrics.showing, player.canShowLiveLyrics,
              viewer.surface == nil || viewer.surface == .nowPlaying,
              viewer.quickLookURL == nil, viewer.emailDocument == nil, viewer.fetching == nil,
              viewer.copyPlan == nil, viewer.shareFile == nil, viewer.infoFile == nil else { return }
        guard let id = intent.userInfo?[WidgetCenter.UserInfoKey.activityID] as? String,
              player.liveLyrics.acceptsTap(id: id) else { return }
        viewer.present(.nowPlaying)
        viewer.playerSection = .lyrics
    }

    private func handleEmailRevisions(_ old: [UUID: String], _ current: [UUID: String]) {
        for (id, revision) in old where current[id] != revision {
            if current[id] == nil { forgetConnectionRoute(id) }
            else { viewer.closeEmail(connectionID: id) }
        }
    }

    private var sampleConnectionIDs: Set<UUID> {
        Set(model.visibleConnections.filter { $0.service.isSampleFixture }.map(\.id))
    }

    private func forgetConnectionRoute(_ id: UUID) {
        let location = LocationRef.connection(id)
        viewer.forget(location)
        browser.invalidate(location, removed: true)
    }

    private var emailRevisions: [UUID: String] {
        model.connections.reduce(into: [:]) { result, connection in
            if connection.service == .email { result[connection.id] = connection.fingerprint }
        }
    }

    private var scheme: ColorScheme? {
        switch appearance {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }
}
