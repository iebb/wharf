import SwiftUI

/// The first page is saved places, not a traversal of them. A directory is
/// listed only after the user asks to see it. The ordinary browser takes over
/// on Open, with all of its existing file, transfer and player actions.
struct MediaLibraryFolderBrowser: View {
    let library: MediaLibrary
    let open: (FolderRoute) -> Void

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var path: [FolderRoute] = []

    // Chat directories, mail and the sample providers don't have ordinary
    // music/video folders. They remain available from Home as before.
    static func supports(_ service: Service) -> Bool {
        service != .telegram && service != .email && !service.isSampleFixture
    }

    var body: some View {
        let connections = model.visibleConnections.filter { Self.supports($0.service) }
        NavigationStack(path: $path) {
            List {
                Section {
                    place(.local, kind: .device, icon: model.deviceIcon())
                    ForEach(model.pickedFolders) { folder in
                        place(.folder(folder.id), kind: .files, icon: model.placeIcon(folder: folder.id))
                    }
                } header: { WharfSectionHeader("Locations") }
                if !connections.isEmpty {
                    Section {
                        ForEach(connections) { connection in
                            place(.connection(connection.id), kind: PlaceKind(connection.service),
                                  icon: model.placeIcon(connection: connection))
                        }
                    } header: { WharfSectionHeader("Connections") }
                }
            }
            .navigationTitle("Browse Folders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                MediaLibraryDirectory(library: library, route: route) {
                    guard path.last == route else { return }
                    dismiss()
                    open(route)
                }
            }
        }
        .onChange(of: BrowserBinding.all(in: model)) { old, new in
            if let location = path.first?.location, old[location] != new[location] {
                path = []
            }
        }
    }

    private func place(_ location: LocationRef, kind: PlaceKind, icon: PlaceIcon) -> some View {
        NavigationLink(value: FolderRoute(location: location, path: "")) {
            WharfDestinationRow(title: model.title(for: location), showsChevron: false) {
                PlaceIconView(icon: icon, kind: kind)
            }
        }
    }
}

private struct MediaLibraryDirectory: View {
    let library: MediaLibrary
    let route: FolderRoute
    let open: () -> Void

    @EnvironmentObject private var model: AppModel
    @State private var items: [EngineItem]?
    @State private var failure: ListingPresentation?
    @State private var request = UUID()
    @State private var query = ""

    private var title: String {
        route.path.isEmpty ? model.title(for: route.location) : (route.path as NSString).lastPathComponent
    }

    var body: some View {
        Group {
            if let items {
                let filtered = items.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
                List(filtered) { item in
                    let child = route.path.isEmpty ? item.name : route.path + "/" + item.name
                    NavigationLink(value: FolderRoute(location: route.location, path: child)) {
                        WharfDestinationRow(title: item.name, showsChevron: false) { WharfFolderGlyph() }
                    }
                }
                .wharfEmptyState(when: filtered.isEmpty, listIsEmpty: true) {
                    if query.isEmpty {
                        WharfEmptyState("No Folders", systemImage: "folder")
                    } else {
                        WharfEmptyState("No Results", systemImage: "magnifyingglass") {
                            Button("Clear Search") { query = "" }.buttonStyle(.wharfPrimaryInline)
                        }
                    }
                }
                .searchable(text: $query, prompt: "Search This Folder")
                .safeAreaInset(edge: .bottom) {
                    Button(library.openTitle, action: open)
                        .buttonStyle(.wharfPrimary)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .background(.bar)
                }
            } else if let failure {
                WharfEmptyState(Text(failure.title), systemImage: "folder", description: Text(failure.message)) {
                    Button("Try Again") { self.failure = nil; request = UUID() }.buttonStyle(.wharfPrimaryInline)
                }
            } else {
                ProgressView("Loading Files…")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: request) {
            guard items == nil, failure == nil, model.allowsFolderRoute(route.location) else { return }
            let binding = BrowserBinding.all(in: model)[route.location]
            do {
                let result = try await model.list(location: route.location, path: route.path)
                guard !Task.isCancelled, binding == BrowserBinding.all(in: model)[route.location] else { return }
                let folders = result.filter { $0.isDir && NameRules.problem(for: $0.name) == nil }
                items = FileSort.apply(folders, key: .name, direction: .ascending)
            } catch {
                guard !Task.isCancelled else { return }
                failure = FileText.listing(error, name: title, isConnection: binding?.connection != nil)
            }
        }
    }
}
