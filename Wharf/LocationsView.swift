import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LocationsView: View {
    @State private var telegramSignOut: Connection?
    @State private var telegramError: String?
    @State private var showRemovalError = false
    @State private var showSampleRemovalError = false
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var isSidebar = false
    /// Home as the iPad content pane: opening a place selects it in the sidebar.
    var isPane = false
    @Binding var phonePath: NavigationPath
    @Binding var padPath: [FolderRoute]
    @Binding var selected: HomeDestination?
    @Binding var compactLocation: LocationRef?

    @State private var query = ""
    @State private var showAdd = false
    @State private var showSettings = false
    @State private var editing: Connection?
    @State private var pendingRemoval: Connection?
    @State private var pendingFolderRemoval: PickedFolder?
    @State private var importFolder = false
    @State private var reauthorizeFolder: PickedFolder?
    @State private var folderError = false
    @State private var showTransfers = false
    /// Home's List or Grid, per device (design rev. 2 §2).
    @AppStorage(HomeView.key) private var savedView = HomeView.list.rawValue
    @State private var gridWidth: CGFloat = 361
    @State private var iconEdit: IconEdit?

    // Split so each modifier chain type-checks in reasonable time.
    var body: some View {
        if isSidebar {
            withSheets(withTelegramDialogs(withSidebarChrome(sidebarList)))
        } else {
            withSheets(withTelegramDialogs(withHomeChrome(home)))
        }
    }

    // MARK: Places

    private struct Place: Identifiable {
        var id: HomeDestination
        var name: String
        var kind: PlaceKind
        var detail: String?
        var detailIsError = false
        var folder: PickedFolder?
        var connection: Connection?
    }

    private var locationPlaces: [Place] {
        var places: [Place] = []
        if matches(model.deviceName) {
            places.append(Place(id: .location(.local), name: model.deviceName, kind: .device))
        }
        if OfflinePlaybackPilot.enabled {
            let title = String(localized: "Offline Playback")
            if matches(title) { places.append(Place(id: .offlinePlayback, name: title, kind: .device)) }
        }
        for folder in model.pickedFolders where matches(folder.name) {
            let stale = model.resolvedFolder(folder) == nil
            places.append(Place(id: .location(.folder(folder.id)), name: folder.name, kind: .files,
                                detail: stale ? String(localized: "Access Needed") : String(localized: "From Files"),
                                detailIsError: stale, folder: folder))
        }
        return places
    }

    private var connectionPlaces: [Place] {
        model.visibleConnections.filter { matches($0.name) || matches(PlaceText.connectionDetail($0)) }.map { connection in
            let failed = model.failedConnections.contains(connection.id)
            return Place(id: .location(.connection(connection.id)), name: connection.name, kind: PlaceKind(connection.service),
                         detail: failed ? String(localized: "Can't Connect") : PlaceText.connectionDetail(connection),
                         detailIsError: failed, connection: connection)
        }
    }

    private func spokenDetail(_ place: Place) -> String {
        if place.kind == .googleDriveSample, place.name == place.detail { return "" }
        return place.detail ?? ""
    }

    private var showsEmptyConnections: Bool { model.visibleConnections.isEmpty && query.isEmpty }

    private func activate(_ place: Place) {
        switch place.id {
        case .location(let location):
            if place.detailIsError, let folder = place.folder {
                reauthorizeFolder = folder
                importFolder = true
            } else {
                open(location)
            }
        case .offlinePlayback:
            if isSidebar || isPane {
                viewer.chooseHome { showOfflinePlayback() }
            } else {
                showOfflinePlayback()
            }
        }
    }

    private func showOfflinePlayback() {
        guard selected != .offlinePlayback else { return }
        // Keep the app-only route selected through compact/wide transitions.
        // Don't revive a provider's old compact stack when resizing this screen.
        compactLocation = nil
        phonePath = NavigationPath([OfflinePlaybackRoute()])
        padPath = []
        selected = .offlinePlayback
    }

    private func leaveOfflinePlayback() {
        if selected == .offlinePlayback { phonePath = NavigationPath() }
    }

    @ViewBuilder
    private func placeMenu(_ place: Place) -> some View {
        if let folder = place.folder {
            Button("Choose Folder Again") { reauthorizeFolder = folder; importFolder = true }
            Button("Change Icon") { iconEdit = makeIconEdit(place) }
            Button("Remove from Locations", role: .destructive) { pendingFolderRemoval = folder }
        } else if let connection = place.connection {
            if !connection.service.isSampleFixture { Button("Edit Connection") { editing = connection } }
            Button("Change Icon") {
                guard model.allowsFolderRoute(.connection(connection.id)) else { return }
                iconEdit = makeIconEdit(place)
            }
            if connection.service == .telegram {
                Button("Sign Out", role: .destructive) { telegramSignOut = connection }
            } else {
                Button("Remove Connection", role: .destructive) {
                    guard model.allowsFolderRoute(.connection(connection.id)) else { return }
                    pendingRemoval = connection
                }
            }
        } else if place.id == .location(.local) {
            Button("Change Icon") { iconEdit = makeIconEdit(place) }
        }
    }

    private func icon(for place: Place) -> PlaceIcon {
        if let connection = place.connection { return model.placeIcon(connection: connection) }
        if let folder = place.folder { return model.placeIcon(folder: folder.id) }
        if place.id == .location(.local) { return model.deviceIcon() }
        return .kind
    }

    private func makeIconEdit(_ place: Place) -> IconEdit {
        let id: UUID
        let automatic: PlaceIcon
        let detail: String?
        if let connection = place.connection {
            id = connection.id
            var choice = PlaceIconStore.load(id)
            choice.photo = nil
            choice.symbol = nil
            let account = ChatIconCache.picture(connection: id, path: "account")
            automatic = IconPolicy.resolved(choice: choice, automatic: IconPolicy.automatic(service: connection.service, site: choice.site, accountPhoto: account), kind: place.kind)
            if connection.service == .telegram, case .chat = automatic {
                detail = String(localized: "Profile Photo")
            } else if case .site = automatic {
                detail = String(localized: "Icon from \(PlaceText.host(from: connection.address))")
            } else {
                detail = nil
            }
        } else if let folder = place.folder {
            id = folder.id
            automatic = .kind
            detail = nil
        } else {
            id = IconChoice.deviceID
            automatic = .kind
            detail = nil
        }
        return IconEdit(id: id, name: place.name, kind: place.kind, automatic: automatic, automaticDetail: detail, existing: PlaceIconStore.load(id), sample: place.connection?.service.isSampleFixture == true)
    }

    private func identifier(_ place: Place) -> String {
        switch place.id {
        case .location(.local): "on-my-device"
        case .location(.folder): "folder-\(place.name)"
        case .location(.connection): "connection-\(place.name)"
        case .location(.shareInbox): "share-inbox"
        case .offlinePlayback: "offline-playback"
        }
    }

    // MARK: Home (List and Grid)

    private var effectiveView: HomeView {
        HomeView.effective(saved: HomeView(rawValue: savedView) ?? .list, accessibilitySize: dynamicTypeSize.isAccessibilitySize)
    }

    private var home: some View {
        ScrollView {
            ZStack(alignment: .top) {
                if effectiveView == .grid {
                    gridContent.transition(.opacity)
                } else {
                    listContent.transition(.opacity)
                }
            }
            .padding(.top, 14)
            .padding(.bottom, 16)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: effectiveView)
        }
        .background(WharfColor.page.ignoresSafeArea())
    }

    private var addFolderButton: some View {
        HeaderAddButton(label: "Add Folder from Files", identifier: "add-folder") { reauthorizeFolder = nil; importFolder = true }
    }

    private var addConnectionButton: some View {
        HeaderAddButton(label: "Add Connection", identifier: "add-connection") { showAdd = true }
    }

    private var noResults: Bool { !query.isEmpty && locationPlaces.isEmpty && connectionPlaces.isEmpty }

    private var listContent: some View {
        let locations = locationPlaces
        let connections = connectionPlaces
        return VStack(spacing: 14) {
            if !locations.isEmpty {
                listCard(title: "Locations", add: addFolderButton) {
                    listRows(locations)
                }
            }
            if showsEmptyConnections {
                listCard(title: "Connections", add: nil as EmptyView?) { emptyConnections }
            } else if !connections.isEmpty {
                listCard(title: "Connections", add: addConnectionButton) { listRows(connections) }
            } else {
                // No connection matches the search: Add Connection stays reachable.
                listCard(title: "Connections", add: addConnectionButton) { EmptyView() }
            }
            if noResults { noResultsView }
        }
        .padding(.horizontal, 16)
    }

    private func listCard<Add: View, Content: View>(title: LocalizedStringKey, add: Add?, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                CardTitle(title: title)
                Spacer(minLength: 8)
                if let add { add.padding(.trailing, -10) }
            }
            .padding(.leading, 16)
            .padding(.trailing, 16)
            .frame(minHeight: 48)
            content()
        }
        .padding(.bottom, 4)
        .wharfCard()
    }

    @ViewBuilder
    private func listRows(_ places: [Place]) -> some View {
        ForEach(Array(places.enumerated()), id: \.element.id) { index, place in
            if index > 0 { CardSeparator(leading: 62) }
            Button { activate(place) } label: { HomeListRow(name: place.name, kind: place.kind, icon: icon(for: place), offline: place.id == .offlinePlayback, detail: place.detail, detailIsError: place.detailIsError) }
                .buttonStyle(HomePressStyle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: place.name))
                .accessibilityValue(Text(verbatim: spokenDetail(place)))
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier(identifier(place))
                .contextMenu { placeMenu(place) }
        }
    }

    /// Adaptive columns, at least 136 pt wide with 12 pt gaps: 2 at 320 pt (review 1).
    private var gridColumnCount: Int { max(1, Int((gridWidth + 12) / (136 + 12))) }

    private var gridContent: some View {
        let locations = locationPlaces
        let connections = connectionPlaces
        return VStack(alignment: .leading, spacing: 0) {
            if !locations.isEmpty {
                gridHeader(title: "Locations", add: addFolderButton)
                gridTiles(locations)
            }
            gridHeader(title: "Connections", add: showsEmptyConnections ? nil : addConnectionButton)
                .padding(.top, locations.isEmpty ? 0 : 14)
            if showsEmptyConnections {
                emptyConnections.wharfCard()
            } else {
                gridTiles(connections)
            }
            if noResults { noResultsView }
        }
        .padding(.horizontal, 16)
        .onGeometryChange(for: CGFloat.self) { $0.size.width - 32 } action: { gridWidth = $0 }
    }

    private func gridHeader<Add: View>(title: LocalizedStringKey, add: Add?) -> some View {
        HStack(spacing: 0) {
            CardTitle(title: title)
            Spacer(minLength: 8)
            if let add { add.padding(.trailing, -10) }
        }
        .padding(.leading, 4)
        .frame(minHeight: 44)
    }

    /// Tiles in a row share the tallest height and grow with their text.
    private func gridTiles(_ places: [Place]) -> some View {
        let count = gridColumnCount
        let rows = stride(from: 0, to: places.count, by: count).map { Array(places[$0..<min($0 + count, places.count)]) }
        return Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            ForEach(rows, id: \.first?.id) { row in
                GridRow {
                    ForEach(row) { place in
                        Button { activate(place) } label: { HomeGridTile(name: place.name, kind: place.kind, icon: icon(for: place), offline: place.id == .offlinePlayback, detail: place.detail, detailIsError: place.detailIsError) }
                            .buttonStyle(HomePressStyle())
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(verbatim: place.name))
                            .accessibilityValue(Text(verbatim: spokenDetail(place)))
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier(identifier(place))
                            .contextMenu { placeMenu(place) }
                    }
                    ForEach(row.count..<count, id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 0).accessibilityHidden(true) }
                }
            }
        }
    }

    private var emptyConnections: some View {
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(WharfColor.accent.opacity(0.13))
                .frame(width: 52, height: 52)
                .overlay {
                    Image(systemName: "server.rack").font(.system(size: 24, weight: .medium)).foregroundStyle(WharfColor.accent)
                }
                .accessibilityHidden(true)
                .padding(.bottom, 8)
            Text("Add Your First Connection")
                .font(.system(size: 17, weight: .semibold))
                .multilineTextAlignment(.center)
            Text("Browse files on your NAS, servers and cloud storage.")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button { showAdd = true } label: {
                Label { Text("Add Connection") } icon: { Image(systemName: "plus").frame(width: 28) }
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .frame(minHeight: 44)
                    .background(WharfColor.primaryAction, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
            .accessibilityIdentifier("add-connection-empty")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 20)
        .accessibilityElement(children: .contain)
    }

    private var noResultsView: some View {
        Text("No Results")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, 48)
    }

    private func withHomeChrome(_ content: some View) -> some View {
        content
        .navigationTitle("Wharf")
        .navigationBarTitleDisplayMode(.large)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BrowserDock(query: $query, prompt: String(localized: "Find a Location"), showTransfers: $showTransfers, background: WharfColor.page)
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                homeViewOptions
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("settings")
            }
        }
    }

    /// The same native Menu + inline Picker folders use: List and Grid.
    private var homeViewOptions: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let saved = HomeView(rawValue: savedView) ?? .list
        let shown = effectiveView
        let note = HomeView.forcedListNote(saved: saved, accessibilitySize: large)
        return Menu {
            Picker(selection: Binding(get: { shown }, set: { savedView = $0.rawValue })) {
                ForEach(HomeView.allCases) { choice in Label(choice.label, systemImage: choice.symbol).tag(choice) }
            } label: { Text("View Options") }
            .pickerStyle(.inline)
            if let note { Section { Text(verbatim: note) } }
        } label: {
            Image(systemName: shown.symbol).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("View Options")
        .accessibilityValue(Text(shown.label))
        .accessibilityHint(note.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
        .accessibilityIdentifier("home-view-options")
    }

    // MARK: iPad sidebar

    private var sidebarList: some View {
        List {
            Section {
                Button {
                    viewer.chooseHome {
                        leaveOfflinePlayback()
                        selected = nil
                        padPath = []
                    }
                } label: {
                    HStack(spacing: 12) {
                        SymbolSquare(fill: WharfColor.accent, symbol: "house.fill", size: 28)
                        Text("Home").foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 52)
                }
                .listRowBackground(selected == nil ? Color.accentColor.opacity(0.12) : Color.clear)
                .accessibilityIdentifier("sidebar-home")
            }
            Section("Locations") {
                ForEach(locationPlaces) { place in sidebarRow(place) }
                Button { reauthorizeFolder = nil; importFolder = true } label: {
                    Label { Text("Add Folder from Files") } icon: { Image(systemName: "plus").frame(width: 28) }
                }
                .foregroundStyle(WharfColor.accent)
                .accessibilityIdentifier("add-folder")
            }
            Section("Connections") {
                if showsEmptyConnections {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Add Your First Connection")
                            .font(.headline)
                        Text("Browse files on your NAS, servers and cloud storage.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("Add Connection") { showAdd = true }
                            .buttonStyle(.borderedProminent)
                            .tint(WharfColor.primaryAction)
                            .accessibilityIdentifier("add-connection-empty")
                    }
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .contain)
                }
                ForEach(connectionPlaces) { place in sidebarRow(place) }
                if !showsEmptyConnections {
                    Button { showAdd = true } label: {
                        Label { Text("Add Connection") } icon: { Image(systemName: "plus").frame(width: 28) }
                    }
                    .foregroundStyle(WharfColor.accent)
                    .accessibilityIdentifier("add-connection")
                }
            }
        }
    }

    private func sidebarRow(_ place: Place) -> some View {
        let isSelected = selected == place.id
        return Button { activate(place) } label: {
            HStack(spacing: 12) {
                HomePlaceIcon(icon: icon(for: place), kind: place.kind, offline: place.id == .offlinePlayback, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: place.name).foregroundStyle(.primary)
                    if let detail = place.detail {
                        Text(verbatim: detail).font(.footnote)
                            .foregroundStyle(place.detailIsError ? WharfColor.error : Color.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .tag(place.id)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: place.name))
        .accessibilityValue(Text(verbatim: spokenDetail(place)))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityIdentifier(identifier(place))
        .contextMenu { placeMenu(place) }
    }

    private func withSidebarChrome(_ content: some View) -> some View {
        content
        .navigationTitle("Wharf")
        .listStyle(.sidebar)
        .searchable(text: $query, prompt: "Find a Location")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("settings")
            }
        }
    }

    private func withTelegramDialogs(_ content: some View) -> some View {
        content
        .confirmationDialog("Sign Out of Telegram?", isPresented: Binding(get: { telegramSignOut != nil }, set: { if !$0 { telegramSignOut = nil } }), titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                guard let connection = telegramSignOut else { return }
                telegramSignOut = nil
                Task {
                    do { viewer.forget(.connection(connection.id)); try await model.signOutTelegram(connection, removing: false) }
                    catch { telegramError = "Couldn't sign out of Telegram. Try again." }
                }
            }
            Button("Cancel", role: .cancel) { telegramSignOut = nil }
        } message: {
            Text("You'll need to sign in again to browse this account in Wharf. Files you've copied to other locations will stay there.")
        }
        .alert("Couldn't Sign Out", isPresented: Binding(get: { telegramError != nil }, set: { if !$0 { telegramError = nil } })) {
            Button("OK", role: .cancel) { telegramError = nil }
        } message: { Text(telegramError ?? "") }
    }

    private func withSheets(_ content: some View) -> some View {
        withConnectionRemoval(content)
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .sheet(isPresented: $showAdd, onDismiss: openSavedConnection) { AddConnectionView() }
        .sheet(item: $editing) { connection in EditConnectionView(connection: connection) }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(item: $iconEdit) { edit in
            ChangeIconSheet(name: edit.name, kind: edit.kind, automatic: edit.automatic, automaticDetail: edit.automaticDetail, existing: edit.existing) { choice in
                guard !edit.sample || model.sampleConnection(for: .connection(edit.id)) != nil else { return }
                model.saveIcon(choice, id: edit.id)
            }
        }
        .fileImporter(isPresented: $importFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                do { let folder = try model.addFolder(url: url, replacing: reauthorizeFolder?.id); open(.folder(folder.id)) }
                catch { folderError = true }
            case .failure: break
            }
            reauthorizeFolder = nil
        }
        .alert("Access Needed", isPresented: $folderError) {
            Button("OK", role: .cancel) { }
        } message: { Text("Choose the folder again from Files to give Wharf access.") }
        .alert(
            "Remove from Locations",
            isPresented: Binding(get: { pendingFolderRemoval != nil }, set: { if !$0 { pendingFolderRemoval = nil } })
        ) {
            Button("Remove from Locations", role: .destructive) {
                if let pendingFolderRemoval { model.removeFolder(pendingFolderRemoval) }
                pendingFolderRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingFolderRemoval = nil }
        } message: {
            Text("The folder stays in Files.")
        }
    }

    private func withConnectionRemoval(_ content: some View) -> some View {
        content
        .confirmationDialog(
            pendingRemoval.map { "Remove “\($0.name)”?" } ?? "",
            isPresented: Binding(get: { pendingRemoval.map { !$0.service.isSampleFixture } ?? false }, set: { if !$0, pendingRemoval?.service.isSampleFixture != true { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove Connection", role: .destructive) {
                if let pendingRemoval, !model.remove(pendingRemoval) { showRemovalError = true }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: {
            Text("This removes the saved connection from Wharf. Files stored there stay where they are.")
        }
        .alert(
            pendingRemoval.map { "Remove “\($0.name)”?" } ?? "",
            isPresented: Binding(get: { pendingRemoval?.service.isSampleFixture == true }, set: { if !$0, pendingRemoval?.service.isSampleFixture == true { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { connection in
            Button("Remove Connection", role: .destructive) {
                if !model.remove(connection) { showSampleRemovalError = true }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { _ in
            Text("This removes the sample connection from Wharf. Copies saved on this device stay where they are.")
        }
        .alert("Couldn’t Remove Connection", isPresented: $showSampleRemovalError) {
            Button("OK", role: .cancel) { }
        } message: { Text("Try again.") }
        .alert("Couldn’t Remove Connection", isPresented: $showRemovalError) {
            Button("OK", role: .cancel) { }
        } message: { Text("The saved sign-in details couldn’t be removed. Try again.") }
    }

    private func openSavedConnection() {
        guard let id = model.savedConnectionID else { return }
        model.savedConnectionID = nil
        open(.connection(id))
    }

    private func matches(_ value: String) -> Bool {
        query.isEmpty || value.localizedStandardContains(query)
    }

    private func open(_ location: LocationRef) {
        guard model.allowsFolderRoute(location) else { return }
        if !isSidebar && !isPane {
            compactLocation = location
            phonePath.append(FolderRoute(location: location, path: ""))
        } else {
            // The highlight moves only once an open viewer has closed, so
            // keeping an unsaved draft leaves it on the original location.
            viewer.chooseLocation(location) { stack in
                guard model.allowsFolderRoute(location) else { return }
                leaveOfflinePlayback()
                selected = .location(location)
                padPath = stack
            }
        }
    }
}

/// Home's List or Grid. Saved per device; at accessibility text sizes Grid
/// shows as List without changing what's saved (design rev. 2 §2).
enum HomeView: String, CaseIterable, Identifiable {
    case list, grid
    static let key = "home.view"
    var id: String { rawValue }
    var label: LocalizedStringKey { self == .grid ? "Grid" : "List" }
    var symbol: String { self == .grid ? "square.grid.2x2" : "list.bullet" }

    static func effective(saved: HomeView, accessibilitySize: Bool) -> HomeView { accessibilitySize ? .list : saved }

    static func forcedListNote(saved: HomeView, accessibilitySize: Bool) -> String? {
        effective(saved: saved, accessibilitySize: accessibilitySize) != saved ? String(localized: "Using List at this text size.") : nil
    }
}

private struct HomePlaceIcon: View {
    let icon: PlaceIcon
    let kind: PlaceKind
    let offline: Bool
    let size: CGFloat

    var body: some View {
        if offline {
            SymbolSquare(fill: WharfColor.dynamic(light: 0x414A68, dark: 0x555E7A),
                         symbol: OfflinePlaybackView.symbol, size: size)
        } else {
            PlaceIconView(icon: icon, kind: kind, size: size)
        }
    }
}

/// A List row: 32 pt kind square, name, detail, chevron (design rev. 2 §3).
private struct HomeListRow: View {
    let name: String
    let kind: PlaceKind
    let icon: PlaceIcon
    let offline: Bool
    let detail: String?
    let detailIsError: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        HStack(alignment: large ? .top : .center, spacing: 14) {
            HomePlaceIcon(icon: icon, kind: kind, offline: offline, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(large ? nil : 1)
                if let detail {
                    Text(verbatim: detail)
                        .font(.footnote)
                        .foregroundStyle(detailIsError ? WharfColor.error : Color.secondary)
                        .lineLimit(large ? nil : 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }
}

/// A Grid tile: card, 40 pt kind square, name at the bottom (design rev. 2 §4).
private struct HomeGridTile: View {
    let name: String
    let kind: PlaceKind
    let icon: PlaceIcon
    let offline: Bool
    let detail: String?
    let detailIsError: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HomePlaceIcon(icon: icon, kind: kind, offline: offline, size: 40)
            Spacer(minLength: 12)
            Text(verbatim: name)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let detail {
                Text(verbatim: detail)
                    .font(.footnote)
                    .foregroundStyle(detailIsError ? WharfColor.error : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.top, 2)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 120, maxHeight: .infinity, alignment: .topLeading)
        .wharfCard()
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// A light press highlight that keeps the card look.
private struct HomePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

private struct IconEdit: Identifiable {
    var id: UUID
    var name: String
    var kind: PlaceKind
    var automatic: PlaceIcon
    var automaticDetail: String?
    var existing: IconChoice
    var sample: Bool
}
