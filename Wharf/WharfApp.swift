import SwiftUI

@main
struct WharfApp: App {
    @StateObject private var model: AppModel
    @StateObject private var playback: PlaybackController
    @StateObject private var viewer: ViewerCenter

    init() {
        let model = AppModel()
        let playback = PlaybackController(model: model)
        _model = StateObject(wrappedValue: model)
        _playback = StateObject(wrappedValue: playback)
        _viewer = StateObject(wrappedValue: ViewerCenter(model: model, playback: playback))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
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

/// Home-only destinations. Offline playback is not a LocationRef and cannot be written to.
enum HomeDestination: Hashable {
    case location(LocationRef)
    case offlinePlayback
}

/// The compact stack accepts this marker alongside its existing FolderRoutes.
struct OfflinePlaybackRoute: Hashable { }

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

    private var navigation: some View {
        Group {
            if sizeClass == .compact {
                NavigationStack(path: $phonePath) {
                    LocationsView(phonePath: $phonePath, padPath: $padPath, selected: $selected, compactLocation: $compactLocation)
                        .navigationDestination(for: FolderRoute.self) { route in
                            FolderView(location: route.location, path: route.path)
                        }
                        .navigationDestination(for: OfflinePlaybackRoute.self) { _ in
                            if OfflinePlaybackPilot.enabled { offlinePlayback(inlineTitle: false) }
                        }
                }
            } else {
                NavigationSplitView {
                    LocationsView(isSidebar: true, phonePath: $phonePath, padPath: $padPath, selected: $selected, compactLocation: $compactLocation)
                        .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 360)
                } detail: {
                    if viewer.surface != nil {
                        ViewerColumn()
                    } else {
                        // Retain the navigation path in RootView while replacing
                        // the list. Keeping a hidden NavigationStack here lets its
                        // toolbar preferences suppress the viewer's own bar.
                        NavigationStack(path: $padPath) {
                            if OfflinePlaybackPilot.enabled, selected == .offlinePlayback {
                                offlinePlayback(inlineTitle: true)
                            } else if case .location(let location)? = selected {
                                FolderView(location: location, path: "")
                                    .id(location)
                                    .navigationDestination(for: FolderRoute.self) { child in
                                        FolderView(location: child.location, path: child.path)
                                    }
                            } else {
                                LocationsView(isPane: true, phonePath: $phonePath, padPath: $padPath, selected: $selected, compactLocation: $compactLocation)
                            }
                        }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
    }

    var body: some View {
        navigation
        .tint(.blue)
        .viewerRoot()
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
            if OfflinePlaybackPilot.enabled, phase == .background { model.suspendOfflineFill() }
            viewer.playback.updateScenePhase(phase)
            if OfflinePlaybackPilot.enabled, phase == .active { model.offlinePlayback.reconcile() }
            // Telegram sends Save to Wharf handed over.
            if phase == .active { Task { await ShareInbox.process(model) } }
        }
        .preferredColorScheme(scheme)
        .task {
            while !Task.isCancelled {
                await model.refreshTransfers()
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    private func handleEmailRevisions(_ old: [UUID: String], _ current: [UUID: String]) {
        for (id, revision) in old where current[id] != revision {
            if current[id] == nil { forgetConnectionRoute(id) }
            else { viewer.closeEmail(connectionID: id) }
        }
    }

    private var sampleConnectionIDs: Set<UUID> {
        Set(model.visibleConnections.filter { $0.service == .dropboxSample }.map(\.id))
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
