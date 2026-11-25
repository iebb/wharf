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
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage("appearance") private var appearance = "system"
    @State private var phonePath: [FolderRoute] = []
    @State private var padPath: [FolderRoute] = []
    @State private var selected: LocationRef? = .local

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
        .preferredColorScheme(scheme)
        .task {
            while !Task.isCancelled {
                await model.refreshTransfers()
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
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
