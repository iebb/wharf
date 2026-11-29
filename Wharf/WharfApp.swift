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

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appearance") private var appearance = "system"
    @State private var phonePath: [FolderRoute] = []
    @State private var padPath: [FolderRoute] = []
    /// iPad starts on Home in the content pane; choosing a place selects it.
    @State private var selected: LocationRef?

    var body: some View {
        Group {
            if sizeClass == .compact {
                NavigationStack(path: $phonePath) {
                    LocationsView(phonePath: $phonePath, padPath: $padPath, selected: $selected)
                        .navigationDestination(for: FolderRoute.self) { route in
                            FolderView(location: route.location, path: route.path)
                        }
                }
            } else {
                NavigationSplitView {
                    LocationsView(isSidebar: true, phonePath: $phonePath, padPath: $padPath, selected: $selected)
                        .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 360)
                } detail: {
                    if viewer.surface != nil {
                        ViewerColumn()
                    } else {
                        // Retain the navigation path in RootView while replacing
                        // the list. Keeping a hidden NavigationStack here lets its
                        // toolbar preferences suppress the viewer's own bar.
                        NavigationStack(path: $padPath) {
                            if let selected {
                                FolderView(location: selected, path: "")
                                    .id(selected)
                                    .navigationDestination(for: FolderRoute.self) { child in
                                        FolderView(location: child.location, path: child.path)
                                    }
                            } else {
                                LocationsView(isPane: true, phonePath: $phonePath, padPath: $padPath, selected: $selected)
                            }
                        }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .tint(.blue)
        .viewerRoot()
        .onChange(of: sizeClass, initial: true) { _, size in viewer.regularWidth = size == .regular }
        .onChange(of: emailRevisions) { old, current in
            for (id, revision) in old where current[id] != revision {
                viewer.closeEmail(connectionID: id)
                if current[id] == nil {
                    let location = LocationRef.connection(id)
                    phonePath.removeAll { $0.location == location }
                    padPath.removeAll { $0.location == location }
                    if selected == location { selected = nil }
                }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            viewer.playback.updateScenePhase(phase)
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
