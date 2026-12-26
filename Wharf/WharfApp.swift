import WidgetKit
import SwiftUI

@main
struct WharfApp: App {
    @StateObject private var model: AppModel
    @StateObject private var playback: PlaybackController
    @StateObject private var viewer: ViewerCenter

    init() {
        #if DEBUG && targetEnvironment(simulator)
        if let sample = DebugDownloadLyricsSample.launch {
            let model = AppModel(isolatedRoot: sample.root)
            let playback = PlaybackController(model: model)
            _model = StateObject(wrappedValue: model)
            _playback = StateObject(wrappedValue: playback)
            _viewer = StateObject(wrappedValue: ViewerCenter(model: model, playback: playback))
            return
        }
        if let sample = DebugOfflineLyricsSample.launch {
            let model = AppModel(isolatedRoot: sample.root)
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
        if let sample = DebugDownloadLyricsSample.launch {
            DebugDownloadLyricsRoot(sample: sample)
        } else if let sample = DebugOfflineLyricsSample.launch {
            DebugOfflineLyricsRoot(sample: sample)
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
    @State private var phonePath = NavigationPath()
    @State private var compactLocation: LocationRef?
    @State private var padPath: [FolderRoute] = []
    /// iPad starts on Home in the content pane; choosing a place selects it.
    @State private var selected: HomeDestination?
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

    /// Keep the same path (library, then any chosen folders) across width
    /// changes and while an iPad player temporarily replaces the detail column.
    private func homeStack(isPane: Bool, bindings: [LocationRef: BrowserBinding]) -> some View {
        NavigationStack(path: $phonePath) {
            LocationsView(isPane: isPane, sidebarBeside: sidebarBeside, sidebarHasMedia: sidebarHasMedia,
                          phonePath: $phonePath, padPath: $padPath,
                          selected: $selected, compactLocation: $compactLocation)
                .navigationDestination(for: FolderRoute.self) { route in
                    FolderView(location: route.location, path: route.path, libraryKind: selected?.library?.kind)
                        .id(bindings[route.location] ?? BrowserBinding(location: route.location))
                }
                .navigationDestination(for: MediaLibrary.self) { library in
                    MediaLibraryView(library: library, playerReturn: $mediaPlayerReturn, query: $mediaQuery) { route in
                        guard selected == .media(library), phonePath.count == 1 else { return }
                        compactLocation = route.location
                        phonePath.append(route)
                    }
                    .id(library)
                }
                .navigationDestination(for: OfflinePlaybackRoute.self) { _ in
                    if OfflinePlaybackPilot.enabled { offlinePlayback(inlineTitle: false) }
                }
        }
        .environment(\.pushFolder, PushFolderAction(stack: "phone") { phonePath.append($0) })
    }

    private var navigation: some View {
        let bindings = BrowserBinding.all(in: model)
        return Group {
            if sizeClass == .compact {
                homeStack(isPane: false, bindings: bindings)
            } else {
                NavigationSplitView(columnVisibility: $columns) {
                    LocationsView(isSidebar: true, phonePath: $phonePath, padPath: $padPath, selected: $selected, compactLocation: $compactLocation)
                        .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 360)
                } detail: {
                    if viewer.surface != nil {
                        ViewerColumn()
                    } else {
                        Group {
                            if selected?.library != nil {
                                homeStack(isPane: true, bindings: bindings)
                            } else {
                                padStack(bindings: bindings)
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.frame(in: .global).minX + proxy.safeAreaInsets.leading
                        } action: { detailLeading = $0 }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
    }

    private func padStack(bindings: [LocationRef: BrowserBinding]) -> some View {
        // Retain the navigation path in RootView while replacing
        // the list. Keeping a hidden NavigationStack here lets its
        // toolbar preferences suppress the viewer's own bar.
        NavigationStack(path: $padPath) {
            if OfflinePlaybackPilot.enabled, selected == .offlinePlayback {
                offlinePlayback(inlineTitle: true)
            } else if case .location(let location)? = selected {
                FolderView(location: location, path: "")
                    .id(bindings[location] ?? BrowserBinding(location: location))
                    .navigationDestination(for: FolderRoute.self) { child in
                        FolderView(location: child.location, path: child.path)
                            .id(bindings[child.location] ?? BrowserBinding(location: child.location))
                    }
            } else {
                LocationsView(isPane: true, sidebarBeside: sidebarBeside, sidebarHasMedia: sidebarHasMedia,
                              phonePath: $phonePath, padPath: $padPath, selected: $selected, compactLocation: $compactLocation)
            }
        }
        .environment(\.pushFolder, PushFolderAction(stack: "pad") { padPath.append($0) })
    }

    var body: some View {
        navigation
        .tint(WharfColor.accent)
        .viewerRoot()
        .background { MediaLibraryPrivacy(libraryVisible: selected?.library != nil) }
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
        .onChange(of: phonePath.count) { _, count in
            viewer.cancelFetch()
            if selected?.library != nil, count <= 1 {
                compactLocation = nil
                if count == 0 { selected = nil }
            }
        }
        .onChange(of: selected?.library) { _, _ in
            mediaPlayerReturn = nil
            mediaQuery = ""
        }
        .onChange(of: padPath) { _, _ in viewer.cancelFetch() }
        .onChange(of: BrowserBinding.all(in: model)) { old, current in
            for (location, previous) in old where current[location] != previous {
                viewer.forget(location)
                let removed = current[location] == nil
                if compactLocation == location {
                    if let library = selected?.library {
                        // Don't connect to a replacement account on a library visit.
                        phonePath = NavigationPath([library])
                        compactLocation = nil
                    } else {
                        phonePath = removed ? NavigationPath() : NavigationPath([FolderRoute(location: location, path: "")])
                        if removed { compactLocation = nil }
                    }
                }
                padPath.removeAll { $0.location == location }
                if removed && selected == .location(location) { selected = nil }
            }
        }
        .onChange(of: phonePath.isEmpty) { _, isEmpty in
            if isEmpty { compactLocation = nil }
            if sizeClass == .compact, isEmpty, selected == .offlinePlayback { selected = nil }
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
        // A compact NavigationPath may also contain Offline Playback markers.
        if compactLocation == location {
            phonePath = NavigationPath()
            compactLocation = nil
        }
        padPath.removeAll { $0.location == location }
        if selected == .location(location) { selected = nil }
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
