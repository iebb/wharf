import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LocationsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.horizontalSizeClass) private var sizeClass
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

    var body: some View {
        List {
            Section("Locations") {
                if matches(model.deviceName) {
                    locationButton(.local, title: model.deviceName, symbol: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                        .accessibilityIdentifier("on-my-device")
                }
                ForEach(model.pickedFolders.filter { matches($0.name) }) { folder in
                    locationButton(.folder(folder.id), title: folder.name, symbol: "folder")
                        .contextMenu {
                            Button("Remove from Locations", role: .destructive) { pendingFolderRemoval = folder }
                        }
                }
                Button("Add Folder from Files") { importFolder = true }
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
                Button("Add Connection") { showAdd = true }
                    .accessibilityIdentifier("add-connection")
            }
        }
        .navigationTitle("Wharf")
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
        .sheet(isPresented: $showAdd) { AddConnectionView() }
        .sheet(item: $editing) { connection in EditConnectionView(connection: connection) }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .fileImporter(isPresented: $importFolder, allowedContentTypes: [.folder]) { result in
            if let url = try? result.get() { try? model.addFolder(url: url) }
        }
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

    private func matches(_ value: String) -> Bool {
        query.isEmpty || value.localizedStandardContains(query)
    }

    private func open(_ location: LocationRef) {
        if sizeClass == .compact {
            phonePath.append(FolderRoute(location: location, path: ""))
        } else {
            selected = location
            padPath = []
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
        }
        .accessibilityLabel(title)
    }

    private func connectionRow(_ connection: Connection) -> some View {
        Button { open(.connection(connection.id)) } label: {
            HStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .frame(width: 32, height: 32)
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(connection.name)
                        .foregroundStyle(.primary)
                    Text(connection.address)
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
        .accessibilityLabel(connection.name)
        .accessibilityIdentifier("connection-\(connection.name)")
        .contextMenu {
            Button("Edit Connection") { editing = connection }
            Button("Remove Connection", role: .destructive) { pendingRemoval = connection }
        }
    }
}

enum WharfColor {
    static let primaryAction = Color(red: 0, green: 90 / 255, blue: 193 / 255)
}
