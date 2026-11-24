import SwiftUI
import QuickLook
import UniformTypeIdentifiers

struct FolderView: View {
    @EnvironmentObject private var model: AppModel
    let location: LocationRef
    let path: String
    @State private var items: [EngineItem] = []
    @State private var loading = true
    @State private var failure: ListingPresentation?
    @State private var query = ""
    @State private var showNewFolder = false
    @State private var newName = ""
    @State private var operationError: String?
    @State private var previewURL: URL?
    @State private var infoItem: EngineItem?
    @State private var importing = false

    private var title: String { path.isEmpty ? model.title(for: location) : (path as NSString).lastPathComponent }
    private var visible: [EngineItem] {
        FileSort.apply(items.filter { query.isEmpty || $0.name.localizedStandardContains(query) }, key: model.sortKey, direction: model.sortDirection)
    }
    private var local: Bool { if case .connection = location { return false }; return true }

    var body: some View {
        List {
            if let failure {
                Section {
                    ContentUnavailableView {
                        Label(failure.title, systemImage: "exclamationmark.triangle")
                    } description: { Text(failure.message) } actions: {
                        Button("Try Again") { Task { await reload() } }
                    }
                }
            }
            if loading && items.isEmpty {
                ProgressView("Loading Files…").frame(maxWidth: .infinity)
            } else if !loading && failure == nil && visible.isEmpty {
                ContentUnavailableView(query.isEmpty ? "This Folder Is Empty" : "No Results", systemImage: query.isEmpty ? "folder" : "magnifyingglass", description: query.isEmpty ? nil : Text("No items in this folder match “\(query)”."))
            }
            ForEach(visible) { item in
                if item.isDir {
                    NavigationLink(value: FolderRoute(location: location, path: joined(item.name))) { row(item) }
                } else {
                    Button { open(item) } label: { row(item) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if local { Button("Open") { open(item) } }
                            Button("Get Info") { infoItem = item }
                        }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search This Folder")
        .refreshable { await reload() }
        .task(id: FolderRoute(location: location, path: path)) { await reload() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort By", selection: $model.sortKey) {
                        ForEach(SortKey.allCases) { key in Text(key.label).tag(key) }
                    }
                    Picker("Order", selection: $model.sortDirection) {
                        ForEach(SortDirection.allCases) { direction in Text(direction.label).tag(direction) }
                    }
                    if local {
                        Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; showNewFolder = true }
                        Button("Upload from Files", systemImage: "square.and.arrow.down") { importing = true }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Folder Options")
            }
        }
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Name", text: $newName)
            Button("Create") { Task { await createFolder() } }
            Button("Cancel", role: .cancel) { }
        }
        .alert("Couldn't Complete the Operation", isPresented: Binding(get: { operationError != nil }, set: { if !$0 { operationError = nil } })) {
            Button("OK") { operationError = nil }
        } message: { Text(operationError ?? "") }
        .quickLookPreview($previewURL)
        .sheet(item: $infoItem) { item in
            NavigationStack {
                Form {
                    LabeledContent("Name", value: item.name)
                    LabeledContent("Kind", value: item.isDir ? "Folder" : (item.name as NSString).pathExtension.uppercased())
                    if item.hasSize { LabeledContent("Size", value: FileText.bytes(item.size)) }
                    LabeledContent("Location", value: model.title(for: location))
                    LabeledContent("Path", value: joined(item.name))
                }
                .navigationTitle("Get Info")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { infoItem = nil } } }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            Task { await importFiles(result) }
        }
    }

    private func row(_ item: EngineItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: FileText.symbol(for: item))
                .font(.title2).frame(width: 32)
                .foregroundStyle(item.isDir ? Color.blue : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.body).foregroundStyle(.primary)
                let metadata = FileText.metadata(for: item)
                if !metadata.isEmpty { Text(metadata).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .frame(minHeight: 64)
        .accessibilityElement(children: .combine)
    }

    private func reload() async {
        loading = true
        failure = nil
        defer { loading = false }
        do { items = try await model.list(location: location, path: path) }
        catch { failure = FileText.listing(error, name: model.title(for: location), isConnection: !local) }
    }

    private func createFolder() async {
        if let problem = NameRules.problem(for: newName) { operationError = problem; return }
        do {
            try await model.mutate(op: "mkdir", location: location, path: joined(newName), isDir: true)
            await reload()
        } catch { operationError = "The folder couldn't be created. Check the name and your access to this location." }
    }

    private func joined(_ name: String) -> String { path.isEmpty ? name : path + "/" + name }

    private func localDirectory() throws -> URL {
        let spec = try model.spec(for: location, directory: path)
        return URL(fileURLWithPath: spec.root, isDirectory: true)
    }

    private func open(_ item: EngineItem) {
        guard local else { infoItem = item; return }
        do { previewURL = try localDirectory().appendingPathComponent(item.name) }
        catch { operationError = "Access to this folder is needed. Add it again from Files." }
    }

    private func importFiles(_ result: Result<[URL], Error>) async {
        do {
            let urls = try result.get()
            let directory = try localDirectory()
            for url in urls {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let destination = directory.appendingPathComponent(url.lastPathComponent)
                guard !FileManager.default.fileExists(atPath: destination.path) else {
                    operationError = "“\(url.lastPathComponent)” already exists. Rename it before importing."
                    continue
                }
                try FileManager.default.copyItem(at: url, to: destination)
            }
            await reload()
        } catch { operationError = "The file couldn't be imported. Check your access to both locations." }
    }
}
