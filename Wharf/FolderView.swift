import SwiftUI
import QuickLook
import UniformTypeIdentifiers

struct FolderView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var playback: PlaybackController
    let location: LocationRef
    let path: String
    var highlightedName: String? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @State private var selecting = false
    @State private var selectedNames: Set<String> = []
    @State private var batchDeleting: [EngineItem] = []
    @State private var deletingBatch = false
    @State private var operationStatus: String?
    @State private var items: [EngineItem] = []
    @State private var loading = true
    @State private var failure: ListingPresentation?
    @State private var query = ""
    @State private var showNewFolder = false
    @State private var newName = ""
    @State private var operationError: OperationProblem?
    @State private var infoItem: EngineItem?
    @State private var importing = false
    @State private var transferPlan: TransferPlan?
    @State private var showTransfers = false
    @State private var renameItem: EngineItem?
    @State private var deleting: EngineItem?
    @State private var editConnection: Connection?
    @State private var renameText = ""
    @State private var media = FolderMediaState()
    @State private var listWidth: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String { path.isEmpty ? model.title(for: location) : (path as NSString).lastPathComponent }
    private var visible: [EngineItem] {
        FileSort.apply(items.filter { query.isEmpty || $0.name.localizedStandardContains(query) }, key: model.sortKey, direction: model.sortDirection)
    }
    private var local: Bool { if case .connection = location { return false }; return true }

    private var selectedItems: [EngineItem] { items.filter { selectedNames.contains($0.name) } }
    private var selectedFiles: [EngineItem] { selectedItems.filter { !$0.isDir } }
    private var useGrid: Bool { media.current(fallback: model.layout) == .grid && !dynamicTypeSize.isAccessibilitySize }

    /// Sits under the mini-player in the list's bottom inset.
    private var browserBottomBar: some View {
        HStack(spacing: 24) {
            if selecting {
                Button("Copy To…") { planSelection(action: "copy") }
                    .disabled(selectedFiles.isEmpty || deletingBatch)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .glassEffect(.regular, in: .capsule)
                Spacer()
                Menu("More") {
                    Button("Move To…") { planSelection(action: "move") }.disabled(selectedFiles.isEmpty)
                    Button("Delete", role: .destructive) { batchDeleting = selectedItems }.disabled(selectedItems.isEmpty)
                }
                .disabled(deletingBatch)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .glassEffect(.regular, in: .capsule)
            } else {
                Spacer()
            }
            Button { showTransfers = true } label: {
                Label("Transfers (\(model.activeTransferCount))", systemImage: "arrow.up.arrow.down")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Transfers")
            .accessibilityValue("\(model.activeTransferCount) active")
            .glassEffect(.regular, in: .circle)
            // As the mini-player: the symbol stays inside its circle at the largest sizes.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityShowsLargeContentViewer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    var body: some View {
        if model.isTelegram(location) {
            TelegramFolderView(location: location, path: path, highlightedName: highlightedName)
        } else {
            ordinaryBody
        }
    }

    private var ordinaryBody: some View {
        ScrollViewReader { proxy in
        List {
            if let failure {
                Section {
                    ContentUnavailableView {
                        Label(failure.title, systemImage: "exclamationmark.triangle")
                    } description: { Text(failure.message) } actions: {
                        Button("Try Again") { Task { await reload() } }
                        if failure.offerEdit, case .connection(let id) = location,
                            let connection = model.connections.first(where: { $0.id == id }) {
                            Button("Edit Connection") { editConnection = connection }
                        }
                    }
                }
            }
            if failure != nil && !items.isEmpty {
                Text("Previously loaded files. Refresh to check availability.").font(.footnote).foregroundStyle(.secondary)
            }
            if loading && items.isEmpty {
                ProgressView("Loading Files…").frame(maxWidth: .infinity)
            } else if !loading && failure == nil && visible.isEmpty {
                ContentUnavailableView {
                    Label(query.isEmpty ? "This Folder Is Empty" : "No Results", systemImage: query.isEmpty ? "folder" : "magnifyingglass")
                } description: {
                    if !query.isEmpty { Text("No items in this folder match “\(query)”.") }
                } actions: {
                    if query.isEmpty {
                        Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; showNewFolder = true }
                            .labelStyle(.titleAndIcon).buttonStyle(.bordered).tint(colorScheme == .dark ? Color.blue : WharfColor.primaryAction).frame(minHeight: 44)
                    }
                }
            }
            if selecting {
                Section {
                    Text("\(selectedNames.count) Selected").font(.headline)
                    Button(visible.allSatisfy { selectedNames.contains($0.name) } && !visible.isEmpty ? "Deselect All" : "Select All") {
                        let names = Set(visible.map(\.name))
                        if names.isSubset(of: selectedNames) { selectedNames.subtract(names) }
                        else { selectedNames.formUnion(names) }
                    }
                    .disabled(visible.isEmpty)
                    if selectedItems.contains(where: \.isDir) {
                        Text("Copy and move apply to selected files only. Selected folders can be deleted; folder copies and moves aren't available.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if let operationStatus { Text(operationStatus).font(.footnote).accessibilityAddTraits(.updatesFrequently) }
            if let kind = media.mediaKind, !visible.isEmpty {
                mediaSections(kind, proxy: proxy)
            } else if useGrid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 16)], spacing: 16) {
                    ForEach(visible) { item in itemControl(item, grid: true).id(item.name) }
                }
                .padding(.vertical, 12)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .listRowSeparator(.hidden)
            } else {
                ForEach(visible) { item in itemControl(item, grid: false).id(item.name) }
            }
        }
        .listStyle(.plain)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: media.presentation)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if playback.isActive && viewer.surface == nil { MiniPlayerBar() }
                browserBottomBar
            }
        }
        .onChange(of: loading) { _, loading in
            if !loading, let highlightedName { proxy.scrollTo(highlightedName, anchor: .center) }
        }
        }

        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search This Folder")
        .refreshable { await reload() }
        .task(id: FolderRoute(location: location, path: path)) {
            media.begin(model: model, location: location, path: path)
            await reload()
        }
        .onChange(of: location) { _, _ in selecting = false; selectedNames = [] }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if selecting { Button("Done") { selecting = false; selectedNames = [] } }
            }
            ToolbarItem(placement: .topBarTrailing) {
                ViewOptionsButton(state: media, items: items, fallback: model.layout) { listSortPickers }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if !selecting { Button("Select Files", systemImage: "checkmark.circle") { selecting = true } }
                    // Music view's Play All replaces Play Folder.
                    if media.mediaKind != .music, visible.contains(where: { !$0.isDir && ViewerRouter.isPlayable($0.name) }) {
                        Button("Play Folder", systemImage: "play.fill") { viewer.playFolder(visible, location: location, directory: path) }
                    }
                    Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; showNewFolder = true }
                    if local {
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
        .alert(operationError?.title ?? "", isPresented: Binding(get: { operationError != nil }, set: { if !$0 { operationError = nil } })) {
            Button("OK") { operationError = nil }
        } message: { Text(operationError?.message ?? "") }
        .sheet(item: $transferPlan) { plan in DestinationPicker(plan: plan) }
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .sheet(item: $editConnection, onDismiss: { Task { await reload() } }) { connection in EditConnectionView(connection: connection) }
        .onChange(of: model.transfers.filter { $0.state == "completed" }.map(\.id)) { Task { await reload() } }
        .onChange(of: viewer.editorClosures) { Task { await reload() } }
        .alert("Rename", isPresented: Binding(get: { renameItem != nil }, set: { if !$0 { renameItem = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") { let item = renameItem; renameItem = nil; if let item { Task { await rename(item) } } }
            Button("Cancel", role: .cancel) { renameItem = nil }
        }
        .confirmationDialog(deleting.map { "Delete “\($0.name)”?" } ?? "Delete", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) { let item = deleting; deleting = nil; if let item { Task { await delete(item) } } }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { Text("This permanently deletes the item and any contained files from “\(model.title(for: location))”.") }
        .confirmationDialog(batchDeleting.count == 1 ? "Delete “\(batchDeleting.first?.name ?? "")”?" : "Delete \(batchDeleting.count) Items?", isPresented: Binding(get: { !batchDeleting.isEmpty }, set: { if !$0 { batchDeleting = [] } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let targets = batchDeleting
                batchDeleting = []
                Task { await deleteSelection(targets) }
            }
            Button("Cancel", role: .cancel) { batchDeleting = [] }
        } message: {
            Text("This permanently deletes the selected items and any contained files from “\(model.title(for: location))”.")
        }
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


    @ViewBuilder
    private var listSortPickers: some View {
        Picker("Sort By", selection: $model.sortKey) {
            ForEach(SortKey.allCases) { key in Text(key.label).tag(key) }
        }
        Picker("Order", selection: $model.sortDirection) {
            ForEach(SortDirection.allCases) { direction in Text(direction.label).tag(direction) }
        }
    }

    private func mediaSections(_ kind: MediaKind, proxy: ScrollViewProxy) -> some View {
        MediaFolderSections(
            kind: kind, items: visible, location: location, directory: path,
            handPicked: media.choice != .automatic, store: media.store, width: listWidth,
            sort: $media.sort, proxy: proxy, selecting: selecting,
            isSelected: { selectedNames.contains($0.name) }, toggle: toggle,
            open: { item, queue in viewer.open(item, location: location, directory: path, siblings: queue) },
            play: { viewer.playFolder($0, location: location, directory: path) },
            actions: { itemActions($0) },
            otherRow: { itemControl($0, grid: false).id($0.name) },
            options: { ViewOptionsMenu(state: media, items: items, fallback: model.layout) { listSortPickers } }
        )
    }

    @ViewBuilder
    private func itemActions(_ item: EngineItem) -> some View {
        if !item.isDir {
            Button("Open") { open(item) }
            if EditorRoute.file(for: item, location: location, directory: path) != nil { Button("Edit") { open(item) } }
            if playback.isActive && ViewerRouter.isPlayable(item.name) {
                Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { playback.playNext(FileRef(item, location: location, directory: path)) }
                Button("Add to Queue", systemImage: "text.append") { playback.addToQueue(FileRef(item, location: location, directory: path)) }
            }
            Button("Copy To…") { transferPlan = TransferPlan(action: "copy", name: item.name, source: location, sourceDirectory: path) }
            Button("Move To…") { transferPlan = TransferPlan(action: "move", name: item.name, source: location, sourceDirectory: path) }
            if local, let url = try? localDirectory().appendingPathComponent(item.name) { ShareLink(item: url) }
        }
        Button("Rename") { renameText = item.name; renameItem = item }
        Button("Get Info") { infoItem = item }
        Button("Delete", role: .destructive) { deleting = item }
    }

    private func rename(_ item: EngineItem) async {
        let change = FileText.Change.rename(item.name)
        if let problem = NameRules.problem(for: renameText) { operationError = OperationProblem(change, problem); return }
        do {
            try await model.mutate(op: "rename", location: location, path: joined(item.name), newPath: renameText, isDir: item.isDir)
            await reload()
        } catch {
            operationError = OperationProblem(change, FileText.change(error, fallback: "The item couldn't be renamed. Check the name and your access to this location."))
        }
    }

    private func delete(_ item: EngineItem) async {
        do { try await model.mutate(op: "delete", location: location, path: joined(item.name), isDir: item.isDir); await reload() }
        catch { operationError = OperationProblem(.delete(item.name), FileText.change(error, fallback: "The item couldn't be deleted. Check your access to this location.")) }
    }

    @ViewBuilder
    private func itemControl(_ item: EngineItem, grid: Bool) -> some View {
        HStack(spacing: 0) {
            if selecting {
                Button { toggle(item) } label: { itemLabel(item, grid: grid) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selectedNames.contains(item.name) ? [.isSelected] : [])
                    .accessibilityHint("Double-tap to toggle selection")
            } else if item.isDir {
                NavigationLink(value: FolderRoute(location: location, path: joined(item.name))) { itemLabel(item, grid: grid) }
                    .contextMenu { itemActions(item) }
            } else {
                Button { open(item) } label: { itemLabel(item, grid: grid) }
                    .buttonStyle(.plain)
                    .contextMenu { itemActions(item) }
            }
        }
        .listRowBackground((selectedNames.contains(item.name) || highlightedName == item.name) ? Color.accentColor.opacity(0.09) : Color.clear)
        .background(grid && (selectedNames.contains(item.name) || highlightedName == item.name) ? Color.accentColor.opacity(0.09) : Color.clear)
        .disabled(deletingBatch)
    }

    private func itemLabel(_ item: EngineItem, grid: Bool) -> some View {
        VStack(spacing: 4) {
            if grid {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: FileText.symbol(for: item))
                        .font(.largeTitle).foregroundStyle(item.isDir ? Color.blue : Color.secondary)
                        .frame(maxWidth: .infinity).frame(height: 80)
                        .accessibilityHidden(true)
                    if selecting { selectionMark(item) }
                }
                Text(item.name).font(.footnote).lineLimit(2).truncationMode(.middle).foregroundStyle(.primary)
            } else {
                HStack(spacing: 12) {
                    if selecting { selectionMark(item) }
                    Image(systemName: FileText.symbol(for: item))
                        .font(.title2).frame(width: 32)
                        .foregroundStyle(item.isDir ? Color.blue : Color.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(.body).foregroundStyle(.primary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                        let metadata = FileText.metadata(for: item)
                        if !metadata.isEmpty { Text(metadata).font(.footnote).foregroundStyle(.secondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1) }
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 76 : 64)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.name)
        .accessibilityValue("\(FileSort.kind(item)), \(FileText.metadata(for: item))")
    }

    private func selectionMark(_ item: EngineItem) -> some View {
        Image(systemName: selectedNames.contains(item.name) ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(selectedNames.contains(item.name) ? Color.accentColor : Color.secondary)
            .frame(width: 44, height: 44).accessibilityHidden(true)
    }

    private func toggle(_ item: EngineItem) {
        if selectedNames.contains(item.name) { selectedNames.remove(item.name) }
        else { selectedNames.insert(item.name) }
    }

    private func planSelection(action: String) {
        let files = selectedFiles
        guard let first = files.first else { return }
        transferPlan = TransferPlan(action: action, name: first.name, source: location, sourceDirectory: path, additionalNames: files.dropFirst().map(\.name))
    }

    private func deleteSelection(_ targets: [EngineItem]) async {
        deletingBatch = true
        defer { deletingBatch = false }
        var failed: [String] = []
        var denied = false
        var count = 0
        for item in targets {
            do {
                try await model.mutate(op: "delete", location: location, path: joined(item.name), isDir: item.isDir)
                selectedNames.remove(item.name)
                count += 1
            } catch {
                failed.append(item.name)
                if FileText.isRefused(error) { denied = true }
            }
        }
        await reload()
        operationStatus = "\(count) items deleted."
        if !failed.isEmpty {
            let reason = denied ? FileText.readOnlyLocation : "Check your access and try again."
            let change: FileText.Change = failed.count == 1 ? .delete(failed[0]) : .deleteItems(failed.count)
            operationError = OperationProblem(change, "Couldn't delete: \(failed.joined(separator: ", ")). These items remain selected. \(reason)")
        }
    }

    private func reload() async {
        loading = true
        failure = nil
        defer { loading = false }
        do {
            items = try await model.list(location: location, path: path)
            await media.listed(items, fallback: model.layout)
        } catch { failure = FileText.listing(error, name: model.title(for: location), isConnection: !local) }
    }

    private func createFolder() async {
        if let problem = NameRules.problem(for: newName) { operationError = OperationProblem(.createFolder, problem); return }
        do {
            try await model.mutate(op: "mkdir", location: location, path: joined(newName), isDir: true)
            await reload()
        } catch { operationError = OperationProblem(.createFolder, FileText.change(error, fallback: "The folder couldn't be created. Check the name and your access to this location.")) }
    }

    private func joined(_ name: String) -> String { path.isEmpty ? name : path + "/" + name }

    private func localDirectory() throws -> URL {
        let spec = try model.spec(for: location, directory: path)
        return URL(fileURLWithPath: spec.root, isDirectory: true)
    }

    private func open(_ item: EngineItem) {
        viewer.open(item, location: location, directory: path, siblings: visible)
    }

    private func importFiles(_ result: Result<[URL], Error>) async {
        // A picker failure has no file to name; the system picker already said why.
        guard let urls = try? result.get(), let first = urls.first else { return }
        var current = first.lastPathComponent
        do {
            let directory = try localDirectory()
            for url in urls {
                current = url.lastPathComponent
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let destination = directory.appendingPathComponent(url.lastPathComponent)
                guard !FileManager.default.fileExists(atPath: destination.path) else {
                    operationError = OperationProblem(.copy(current), "“\(current)” already exists. Rename it before importing.")
                    continue
                }
                try FileManager.default.copyItem(at: url, to: destination)
            }
            await reload()
        } catch { operationError = OperationProblem(.copy(current), "The file couldn't be imported. Check your access to both locations.") }
    }
}

/// A failed change: an action title and the reason.
private struct OperationProblem {
    let title: String
    let message: String

    init(_ change: FileText.Change, _ message: String) {
        title = change.failureTitle
        self.message = message
    }
}
