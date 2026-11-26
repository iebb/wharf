import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LocationsView: View {
    @State private var telegramSignOut: Connection?
    @State private var telegramError: String?
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    var isSidebar = false
    @Binding var phonePath: [FolderRoute]
    @Binding var padPath: [FolderRoute]
    @Binding var selected: LocationRef?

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

    // Split so each modifier chain type-checks in reasonable time.
    var body: some View {
        withSheets(withTelegramDialogs(withChrome(locationsList)))
    }

    private var locationsList: some View {
        List {
            Section("Locations") {
                if matches(model.deviceName) {
                    locationButton(.local, title: model.deviceName, symbol: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                        .accessibilityIdentifier("on-my-device")
                }
                ForEach(model.pickedFolders.filter { matches($0.name) }) { folder in
                    let needsAccess = model.resolvedFolder(folder) == nil
                    let isSelected: Bool = selected == LocationRef.folder(folder.id)
                    let rowBackground: Color = isSidebar && isSelected ? Color.accentColor.opacity(0.12) : Color.clear
                    Button {
                        if needsAccess { reauthorizeFolder = folder; importFolder = true }
                        else { open(.folder(folder.id)) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder").frame(width: 32).foregroundStyle(.blue).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(folder.name).foregroundStyle(.primary)
                                if needsAccess { Text("Access Needed").font(.footnote).foregroundStyle(.secondary) }
                            }
                        }.frame(minHeight: 64)
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 16))
                    .tag(LocationRef.folder(folder.id))
                    .listRowBackground(rowBackground)
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    .contextMenu {
                        Button("Choose Folder Again") { reauthorizeFolder = folder; importFolder = true }
                        Button("Remove from Locations", role: .destructive) { pendingFolderRemoval = folder }
                    }
                }
                Button("Add Folder from Files") { reauthorizeFolder = nil; importFolder = true }
                    .accessibilityIdentifier("add-folder")
            }
            Section("Connections") {
                if model.connections.isEmpty && query.isEmpty {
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
                ForEach(model.connections.filter { matches($0.name) || matches($0.address) }) { connection in
                    connectionRow(connection)
                }
                if !model.connections.isEmpty || !query.isEmpty {
                    Button("Add Connection") { showAdd = true }.accessibilityIdentifier("add-connection")
                }
            }
        }
    }

    private func withChrome(_ content: some View) -> some View {
        content
        .navigationTitle("Wharf")
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(.systemBackground))
        .modifier(SidebarSearch(isSidebar: isSidebar, query: $query))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !isSidebar {
                BrowserDock(query: $query, prompt: String(localized: "Find a Location"), showTransfers: $showTransfers)
            }
        }
        .toolbar {
            // The empty Connections state has its own prominent Add Connection.
            if !model.connections.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add Connection")
                }
            }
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
        content
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .sheet(isPresented: $showAdd, onDismiss: openSavedConnection) { AddConnectionView() }
        .sheet(item: $editing) { connection in EditConnectionView(connection: connection) }
        .sheet(isPresented: $showSettings) { SettingsView() }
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
        .confirmationDialog(
            pendingRemoval.map { "Remove “\($0.name)”?" } ?? "",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove Connection", role: .destructive) {
                if let pendingRemoval { model.remove(pendingRemoval) }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: {
            Text("This removes the saved connection from Wharf. Files stored there stay where they are.")
        }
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

    private func openSavedConnection() {
        guard let id = model.savedConnectionID else { return }
        model.savedConnectionID = nil
        open(.connection(id))
    }

    private func matches(_ value: String) -> Bool {
        query.isEmpty || value.localizedStandardContains(query)
    }

    private func open(_ location: LocationRef) {
        if !isSidebar {
            phonePath.append(FolderRoute(location: location, path: ""))
        } else {
            // The highlight moves only once an open viewer has closed, so
            // keeping an unsaved draft leaves it on the original location.
            viewer.chooseLocation(location) { stack in
                selected = location
                padPath = stack
            }
        }
    }

    private func locationButton(_ location: LocationRef, title: String, symbol: String) -> some View {
        Button { open(location) } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .frame(width: 32, height: 32)
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .frame(minHeight: 64)
            .padding(.horizontal, 8)
            .background(isSidebar && selected == location ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 16))
        .tag(location)
        .accessibilityLabel(title)
        .listRowBackground(Color.clear)
        .accessibilityAddTraits(selected == location ? [.isSelected] : [])
    }

    private func connectionDetail(_ connection: Connection) -> String {
        if connection.service.isS3 { return "\(connection.bucket ?? "") · \(connection.region ?? "")" }
        if connection.service == .telegram && !connection.share.isEmpty { return "\(connection.address) · @\(connection.share)" }
        return connection.address
    }

    private func connectionRow(_ connection: Connection) -> some View {
        let isSelected: Bool = selected == LocationRef.connection(connection.id)
        let rowBackground: Color = isSidebar && isSelected ? Color.accentColor.opacity(0.12) : Color.clear
        return Button { open(.connection(connection.id)) } label: {
            HStack(spacing: 12) {
                Image(systemName: connection.service.symbol)
                    .frame(width: 32, height: 32)
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(connection.name)
                        .foregroundStyle(.primary)
                    Text(connectionDetail(connection))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if model.failedConnections.contains(connection.id) {
                        Text("Can't Connect")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 64)
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 16))
        .tag(LocationRef.connection(connection.id))
        .listRowBackground(rowBackground)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityLabel(connection.name)
        .accessibilityIdentifier("connection-\(connection.name)")
        .contextMenu {
            if connection.service == .telegram {
                Button("Edit Connection") { editing = connection }
                Button("Sign Out", role: .destructive) { telegramSignOut = connection }
            } else {
                Button("Edit Connection") { editing = connection }
                Button("Remove Connection", role: .destructive) { pendingRemoval = connection }
            }
        }
    }
}

/// The iPad sidebar keeps the system search field; the dock belongs to the
/// content column beside it.
private struct SidebarSearch: ViewModifier {
    let isSidebar: Bool
    @Binding var query: String
    func body(content: Content) -> some View {
        if isSidebar { content.searchable(text: $query, prompt: "Find a Location") } else { content }
    }
}

enum WharfColor {
    static let primaryAction = Color(red: 0, green: 90 / 255, blue: 193 / 255)
    /// Video surround in either appearance (#080B10).
    static let playerSurround = Color(red: 8 / 255, green: 11 / 255, blue: 16 / 255)
}
