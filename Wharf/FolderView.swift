import SwiftUI
import QuickLook
import UniformTypeIdentifiers

struct FolderView: View {
    private struct Listing {
        let route: FolderRoute
        let items: [EngineItem]
        let lyricsLinks: MusicLyricsLinks
    }

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var playback: PlaybackController
    let location: LocationRef
    let path: String
    var highlightedName: String? = nil
    var revealDownloadedFile: Bool = false
    @AccessibilityFocusState(for: .voiceOver) private var downloadedFileFocused: Bool
    @State private var didFocusDownloadedFile = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @State private var selecting = false
    @State private var selectedNames: Set<String> = []
    @State private var batchDeleting: [EngineItem] = []
    @State private var deletingBatch = false
    @State private var operationStatus: String?
    @State private var listing: Listing?
    @State private var reloadID: UUID?
    @State private var loading = true
    @State private var failure: ListingPresentation?
    @State private var nextSamplePage: URL?
    @State private var samplePageFailed = false
    @State private var googlePager: GoogleDriveSample.Pager?
    @State private var query = ""
    @State private var showNewFolder = false
    @State private var newName = ""
    @State private var operationError: OperationProblem?
    @State private var samplePreviewItem: EngineItem?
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

    private var title: String {
        if path.isEmpty { return model.title(for: location) }
        if googleDriveSample, let connection = model.sampleConnection(for: location) {
            return GoogleDriveSample.folderName(in: connection, directory: path) ?? GoogleDriveSample.defaultName
        }
        if oneDriveSample { return OneDriveSample.folderName(path: path) ?? OneDriveSample.defaultName }
        return (path as NSString).lastPathComponent
    }
    private var route: FolderRoute { FolderRoute(location: location, path: path) }
    private var currentListing: Listing? { listing?.route == route ? listing : nil }
    private var items: [EngineItem] { currentListing?.items ?? [] }
    private var sample: Bool { model.isSampleFixture(location) }
    private var oneDriveSample: Bool { model.sampleService(for: location) == .oneDriveSample }
    private var googleDriveSample: Bool { model.sampleService(for: location) == .googleDriveSample }
    private func isGoogleDoc(_ item: EngineItem) -> Bool {
        googleDriveSample && model.googleDriveFile(location: location, directory: path, path: item.path)?.kind == .document
    }
    private func rowKey(_ item: EngineItem) -> String { googleDriveSample ? item.path : item.name }
    private func canPreviewSample(_ item: EngineItem) -> Bool {
        if googleDriveSample { return model.googleDriveFile(location: location, directory: path, path: item.path) != nil }
        return oneDriveSample ? OneDriveSample.canPreview(path: item.path) : DropboxSample.canPreview(path: item.path)
    }
    private var presentedMediaKind: MediaKind? {
        // Show in Folder for a Download uses name-addressable native rows,
        // independently of the user's saved layout.
        if revealDownloadedFile || sample { return nil }
        // Keep the existing reveal for linked lyrics hidden by Music.
        if media.mediaKind == .music, let highlightedName,
           failure == nil, currentListing?.lyricsLinks.hidesFile(named: highlightedName) == true { return nil }
        return media.mediaKind
    }
    private var musicLyricsLinks: MusicLyricsLinks? { presentedMediaKind == .music && failure == nil ? currentListing?.lyricsLinks : nil }
    private var presentedItems: [EngineItem] { musicLyricsLinks?.visibleItems(in: items) ?? items }
    private var visible: [EngineItem] {
        FileSort.apply(presentedItems.filter { query.isEmpty || $0.name.localizedStandardContains(query) }, key: model.sortKey, direction: model.sortDirection)
    }
    private var local: Bool { if case .connection = location { return false }; return true }

    private var selectedItems: [EngineItem] { presentedItems.filter { selectedNames.contains(rowKey($0)) } }
    private var selectedCount: Int { presentedMediaKind == .music ? selectedItems.count : selectedNames.count }
    private var selectableVisible: [EngineItem] { googleDriveSample ? visible.filter { !$0.isDir && !isGoogleDoc($0) } : visible }
    private func showsSelection(_ item: EngineItem) -> Bool {
        selecting && (!googleDriveSample || (!item.isDir && !isGoogleDoc(item)))
    }
    private var selectedFiles: [EngineItem] { selectedItems.filter { !$0.isDir } }
    private var offersDownload: Bool { viewer.canDownload(from: location) }
    private var canDownloadSelection: Bool {
        offersDownload && !loading && failure == nil && !deletingBatch && !selectedNames.isEmpty &&
            selectedItems.count == selectedNames.count && selectedItems.allSatisfy { !$0.isDir && !isGoogleDoc($0) }
    }
    private var useGrid: Bool {
        !revealDownloadedFile && media.current(fallback: model.layout) == .grid && !dynamicTypeSize.isAccessibilitySize
    }

    /// Selection actions sit above the same search and Transfers row.
    @ViewBuilder
    private var selectionActions: some View {
        if selecting {
            FileSelectionActions {
                if offersDownload {
                    Button {
                        guard canDownloadSelection else { return }
                        planSelection(action: "copy", intent: .download)
                    } label: {
                        Label("Download…", systemImage: "arrow.down.to.line").frame(minHeight: 44)
                    }
                    .disabled(!canDownloadSelection)
                }
                if !sample {
                    Button {
                        planSelection(action: "copy")
                    } label: {
                        Text("Copy To…").frame(minHeight: 44)
                    }
                    .disabled(selectedFiles.isEmpty || deletingBatch)
                }
            } other: {
                if !sample {
                    Menu {
                        Button("Move To…") { planSelection(action: "move") }.disabled(selectedFiles.isEmpty)
                        Button("Delete", role: .destructive) { batchDeleting = selectedItems }.disabled(selectedItems.isEmpty)
                    } label: {
                        Text("More").frame(minHeight: 44)
                    }
                    .disabled(deletingBatch)
                }
            }
        }
    }

    var body: some View {
        if !model.allowsFolderRoute(location) {
            ContentUnavailableView("Connection Unavailable", systemImage: "folder")
        } else if model.isEmail(location) {
            if let connection = model.emailConnection(for: location) {
                EmailFolderView(connection: connection, path: path).id(route)
            } else {
                // A stale route must not open the fixture or the generic file browser.
                ContentUnavailableView("Connection Unavailable", systemImage: "folder")
            }
        } else if model.isTelegram(location) {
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
            } else if !loading && failure == nil && !samplePageFailed && visible.isEmpty {
                ContentUnavailableView {
                    Label(query.isEmpty ? "This Folder Is Empty" : "No Results", systemImage: query.isEmpty ? "folder" : "magnifyingglass")
                } description: {
                    if !query.isEmpty { Text("No items in this folder match “\(query)”.") }
                } actions: {
                    if query.isEmpty && !sample {
                        Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; showNewFolder = true }
                            .labelStyle(.titleAndIcon).buttonStyle(.bordered).tint(colorScheme == .dark ? Color.blue : WharfColor.primaryAction).frame(minHeight: 44)
                    }
                }
            }
            if (oneDriveSample || googleDriveSample), failure == nil, currentListing != nil {
                Text("You can’t save files to this location.")
                    .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
            }
            if selecting {
                Section {
                    Text("\(selectedCount) Selected").font(.headline)
                    Button(selectableVisible.allSatisfy { selectedNames.contains(rowKey($0)) } && !selectableVisible.isEmpty ? "Deselect All" : "Select All") {
                        let names = Set(selectableVisible.map(rowKey))
                        if names.isSubset(of: selectedNames) { selectedNames.subtract(names) }
                        else { selectedNames.formUnion(names) }
                    }
                    .disabled(selectableVisible.isEmpty)
                    if !sample && selectedItems.contains(where: \.isDir) {
                        Text("Copy and move apply to selected files only. Selected folders can be deleted; folder copies and moves aren't available.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if let operationStatus { Text(operationStatus).font(.footnote).accessibilityAddTraits(.updatesFrequently) }
            if let kind = presentedMediaKind, !visible.isEmpty {
                mediaSections(kind, proxy: proxy)
            } else if useGrid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 16)], spacing: 16) {
                    ForEach(visible) { item in itemControl(item, grid: true).id(rowKey(item)) }
                }
                .padding(.vertical, 12)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .listRowSeparator(.hidden)
            } else {
                ForEach(visible) { item in itemControl(item, grid: false).id(rowKey(item)) }
            }
            if currentListing != nil && samplePageFailed {
                Section {
                    Text(googleDriveSample ? GoogleDriveSample.listingTitle : OneDriveSample.listingTitle).font(.headline)
                    if googleDriveSample {
                        Text(DropboxSample.errorDetail).foregroundStyle(WharfColor.mutedForeground)
                        Button("Try Again") { Task { await retryGooglePages() } }
                            .accessibilityIdentifier("google-drive-sample-list-retry")
                    } else {
                        Button("Try Again") { retrySamplePage() }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(.systemBackground))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: media.presentation)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BrowserDock(query: $query, prompt: String(localized: "Search This Folder"), showTransfers: $showTransfers) {
                selectionActions
            }
        }
        .onChange(of: loading) { _, loading in
            if !loading, let highlightedName { proxy.scrollTo(highlightedName, anchor: .center) }
        }
        }

        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reload() }
        .task(id: FolderRoute(location: location, path: path)) {
            media.begin(model: model, location: location, path: path, directory: sample)
            await reload()
        }
        .onChange(of: route) { _, _ in selecting = false; selectedNames = [] }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if selecting { Button("Done") { selecting = false; selectedNames = [] } }
            }
            ToolbarItem(placement: .topBarTrailing) {
                ViewOptionsButton(state: media, items: items, fallback: model.layout, listSort: { listSortPickers },
                                  allowedChoices: sample ? [.list, .grid] : FolderViewChoice.allCases)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if !selecting { Button("Select Files", systemImage: "checkmark.circle") { selecting = true } }
                    // Music view's Play All replaces Play Folder.
                    if !sample, presentedMediaKind != .music, visible.contains(where: { !$0.isDir && ViewerRouter.isPlayable($0.name) }) {
                        Button("Play Folder", systemImage: "play.fill") { viewer.playFolder(visible, location: location, directory: path) }
                    }
                    if !sample { Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; showNewFolder = true } }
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
        .sheet(item: $samplePreviewItem) { item in
            if googleDriveSample { GoogleDriveSamplePreview(location: location, directory: path, item: item) }
            else { SampleFilePreview(location: location, item: item) }
        }
        .sheet(item: $transferPlan) { plan in DestinationPicker(plan: plan) }
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .sheet(item: $editConnection, onDismiss: { Task { await reload() } }) { connection in EditConnectionView(connection: connection) }
        .onChange(of: model.transfers.filter { $0.state == "completed" }.map(\.id)) { Task { await reloadAfterMutation() } }
        .onChange(of: viewer.editorClosures) { Task { await reloadAfterMutation() } }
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
                let targets = musicLyricsLinks?.visibleItems(in: batchDeleting) ?? batchDeleting
                batchDeleting = []
                if !targets.isEmpty { Task { await deleteSelection(targets) } }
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
            kind: kind, items: visible, lyricsLinks: musicLyricsLinks ?? MusicLyricsLinks(), location: location, directory: path,
            handPicked: media.choice != .automatic, store: media.store, width: listWidth,
            sort: $media.sort, proxy: proxy, selecting: selecting,
            isSelected: { selectedNames.contains(rowKey($0)) }, toggle: toggle,
            open: { item, queue in viewer.open(item, location: location, directory: path, siblings: queue) },
            play: { viewer.playFolder($0, location: location, directory: path) },
            actions: { itemActions($0) },
            otherRow: { itemControl($0, grid: false).id($0.name) },
            options: { ViewOptionsMenu(state: media, items: items, fallback: model.layout) { listSortPickers } }
        )
    }

    @ViewBuilder
    private func itemActions(_ item: EngineItem) -> some View {
        if sample {
            if !item.isDir, failure == nil {
                if canPreviewSample(item) { Button("Open") { open(item) }.disabled(loading) }
                if googleDriveSample {
                    let pdf = isGoogleDoc(item)
                    Button(pdf ? "Export PDF…" : "Download…", systemImage: pdf ? "arrow.down.doc" : "arrow.down.to.line") {
                        guard offersDownload, !loading, failure == nil, items.contains(item) else { return }
                        transferPlan = TransferPlan.googleDriveFile(item, source: location, directory: path, pdf: pdf)
                    }
                    .disabled(loading || !offersDownload)
                } else if offersDownload {
                    Button("Download…", systemImage: "arrow.down.to.line") {
                        guard offersDownload, !loading, failure == nil, items.contains(item) else { return }
                        var plan = TransferPlan(action: "copy", name: item.name, source: location, sourceDirectory: path, intent: .download)
                        plan.sourcePaths[item.name] = item.path
                        transferPlan = plan
                    }
                    .disabled(loading)
                }
            }
        } else {
            if !item.isDir {
                Button("Open") { open(item) }
                if EditorRoute.file(for: item, location: location, directory: path) != nil { Button("Edit") { open(item) } }
                if playback.isActive && !playback.isOfflinePlayback && ViewerRouter.isPlayable(item.name) {
                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { playback.playNext(FileRef(item, location: location, directory: path)) }
                    Button("Add to Queue", systemImage: "text.append") { playback.addToQueue(FileRef(item, location: location, directory: path)) }
                }
                if offersDownload && failure == nil {
                    Button("Download…", systemImage: "arrow.down.to.line") {
                        guard offersDownload, !loading, failure == nil, items.contains(item) else { return }
                        transferPlan = TransferPlan(action: "copy", name: item.name, source: location, sourceDirectory: path, intent: .download)
                    }
                    .disabled(loading)
                }
                if failure == nil, model.canCacheForOffline(FileRef(item, location: location, directory: path)) {
                    Button("Cache for Offline Playback", systemImage: "play.rectangle") {
                        guard !loading, failure == nil, items.contains(item) else { return }
                        model.cacheForOffline(FileRef(item, location: location, directory: path))
                    }
                    .disabled(loading)
                }
                Button("Copy To…") { transferPlan = TransferPlan(action: "copy", name: item.name, source: location, sourceDirectory: path) }
                Button("Move To…") { transferPlan = TransferPlan(action: "move", name: item.name, source: location, sourceDirectory: path) }
                if local, let url = try? localDirectory().appendingPathComponent(item.name) { ShareLink(item: url) }
            }
            Button("Rename") { renameText = item.name; renameItem = item }
            Button("Get Info") { infoItem = item }
            Button("Delete", role: .destructive) { deleting = item }
        }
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
            if showsSelection(item) {
                Button { toggle(item) } label: { itemLabel(item, grid: grid) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selectedNames.contains(rowKey(item)) ? [.isSelected] : [])
                    .accessibilityHint("Double-tap to toggle selection")
            } else if item.isDir {
                NavigationLink(value: FolderRoute(location: location, path: (oneDriveSample || googleDriveSample) ? item.path : joined(item.name))) { itemLabel(item, grid: grid) }
                    .contextMenu { itemActions(item) }
            } else {
                let openButton = Button { open(item) } label: { itemLabel(item, grid: grid) }
                    .buttonStyle(.plain)
                    .contextMenu { itemActions(item) }
                if revealDownloadedFile, !grid, item.name == highlightedName {
                    openButton
                        .accessibilityFocused($downloadedFileFocused)
                        .task(id: loading) {
                            guard !loading, failure == nil, !didFocusDownloadedFile else { return }
                            // Let the List's scroll reveal materialize the row
                            // before requesting VoiceOver focus in the sheet.
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            didFocusDownloadedFile = true
                            downloadedFileFocused = true
                        }
                } else {
                    openButton
                }
            }
        }
        .listRowBackground((selectedNames.contains(rowKey(item)) || highlightedName == item.name) ? Color.accentColor.opacity(0.09) : Color.clear)
        .background(grid && (selectedNames.contains(rowKey(item)) || highlightedName == item.name) ? Color.accentColor.opacity(0.09) : Color.clear)
        .disabled(deletingBatch)
    }

    private func itemLabel(_ item: EngineItem, grid: Bool) -> some View {
        VStack(spacing: 4) {
            if grid {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: isGoogleDoc(item) ? "doc.text" : FileText.symbol(for: item))
                        .font(.largeTitle).foregroundStyle(item.isDir ? Color.blue : Color.secondary)
                        .frame(maxWidth: .infinity).frame(height: 80)
                        .accessibilityHidden(true)
                    if showsSelection(item) { selectionMark(item) }
                }
                Text(item.name).font(.footnote).lineLimit(2).truncationMode(.middle).foregroundStyle(.primary)
                if isGoogleDoc(item) { Text("Google Doc").font(.caption).foregroundStyle(.secondary) }
            } else {
                HStack(spacing: 12) {
                    if showsSelection(item) { selectionMark(item) }
                    Image(systemName: isGoogleDoc(item) ? "doc.text" : FileText.symbol(for: item))
                        .font(.title2).frame(width: 32)
                        .foregroundStyle(item.isDir ? Color.blue : Color.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(.body).foregroundStyle(.primary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                        let metadata = isGoogleDoc(item) ? String(localized: "Google Doc") : FileText.metadata(for: item)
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
        .accessibilityValue(isGoogleDoc(item) ? String(localized: "Google Doc") : "\(FileSort.kind(item)), \(FileText.metadata(for: item))")
        .accessibilityIdentifier("google-drive-sample-item-\(item.path.split(separator: "/").last.map(String.init) ?? "")", isEnabled: googleDriveSample)
    }

    private func selectionMark(_ item: EngineItem) -> some View {
        Image(systemName: selectedNames.contains(rowKey(item)) ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(selectedNames.contains(rowKey(item)) ? Color.accentColor : Color.secondary)
            .frame(width: 44, height: 44).accessibilityHidden(true)
    }

    private func toggle(_ item: EngineItem) {
        if selectedNames.contains(rowKey(item)) { selectedNames.remove(rowKey(item)) }
        else { selectedNames.insert(rowKey(item)) }
    }

    private func planSelection(action: String, intent: TransferIntent? = nil) {
        guard !sample || (intent == .download && canDownloadSelection) else { return }
        let files = selectedFiles
        guard let first = files.first else { return }
        if googleDriveSample {
            transferPlan = TransferPlan(action: action, name: first.path, source: location, sourceDirectory: path,
                                        additionalNames: files.dropFirst().map(\.path),
                                        sourcePaths: Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.path) }),
                                        sourceFileNames: Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.name) }), intent: intent)
            return
        }
        var plan = TransferPlan(action: action, name: first.name, source: location, sourceDirectory: path,
                                additionalNames: files.dropFirst().map(\.name), intent: intent)
        if oneDriveSample {
            for file in files { plan.sourcePaths[file.name] = file.path }
        }
        transferPlan = plan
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
                selectedNames.remove(rowKey(item))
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
            let change = FileText.Change.deleteFailure(failed) ?? .deleteItems(failed.count)
            operationError = OperationProblem(change, "Couldn't delete: \(failed.joined(separator: ", ")). These items remain selected. \(reason)")
        }
    }

    private func reloadAfterMutation() async {
        await Self.reloadAfterMutation(service: model.sampleService(for: location)) { await reload() }
    }

    @MainActor static func reloadAfterMutation(service: Service?, reload: () async -> Void) async {
        // This fixture cannot be a destination or be edited. Unrelated mutations
        // must not reset its active listing or replace a failed continuation.
        guard service != .oneDriveSample, service != .googleDriveSample else { return }
        await reload()
    }

    private func reload() async {
        let request = UUID()
        reloadID = request
        loading = true
        defer { if reloadID == request { loading = false } }
        nextSamplePage = nil
        samplePageFailed = false
        if googleDriveSample {
            googlePager = GoogleDriveSample.Pager()
            failure = nil
            await loadGooglePages(request: request)
            return
        }
        do {
            if oneDriveSample {
                let page = try model.oneDriveChildren(location: location, path: path, nextLink: nil)
                guard reloadID == request, !Task.isCancelled, model.allowsFolderRoute(location) else { return }
                setSampleListing(page, previous: [])
                failure = nil
                if nextSamplePage != nil {
                    await Task.yield()
                    guard reloadID == request, !Task.isCancelled else { return }
                    retrySamplePage()
                }
                return
            }
            let items = try await model.list(location: location, path: path)
            guard reloadID == request, !Task.isCancelled, model.allowsFolderRoute(location) else { return }
            let lyricsLinks = MusicLyricsLinks(listing: items, source: local ? .local : .connection)
            listing = Listing(route: route, items: items, lyricsLinks: lyricsLinks)
            failure = nil
            if !sample { await media.listed(items, fallback: model.layout) }
        } catch {
            guard reloadID == request, !Task.isCancelled, model.allowsFolderRoute(location) else { return }
            failure = sample
                ? ListingPresentation(title: oneDriveSample ? OneDriveSample.listingTitle : DropboxSample.errorTitle, message: DropboxSample.errorDetail,
                                      offerEdit: false, offerGoUp: false, offerRetry: true, detail: nil)
                : FileText.listing(error, name: model.title(for: location), isConnection: !local)
        }
    }

    @MainActor private func retryGooglePages() async {
        guard googleDriveSample, !loading, samplePageFailed, model.allowsFolderRoute(location) else { return }
        if googlePager?.stopped != false { await reload(); return }
        let request = UUID()
        reloadID = request
        loading = true
        defer { if reloadID == request { loading = false } }
        await loadGooglePages(request: request)
    }

    @MainActor private func loadGooglePages(request: UUID) async {
        guard var pager = googlePager else { return }
        while !pager.finished {
            guard reloadID == request, !Task.isCancelled, model.allowsFolderRoute(location) else { return }
            do {
                try pager.advance { try model.googleDrivePage(location: location, directory: path, token: $0) }
                googlePager = pager
                let items = pager.items
                listing = Listing(route: route, items: items, lyricsLinks: MusicLyricsLinks(listing: items, source: .connection))
                samplePageFailed = false
                if !pager.finished { await Task.yield() }
            } catch is CancellationError {
                return
            } catch {
                googlePager = pager
                if currentListing == nil {
                    listing = Listing(route: route, items: [], lyricsLinks: MusicLyricsLinks(listing: [], source: .connection))
                }
                samplePageFailed = true
                return
            }
        }
    }

    private func setSampleListing(_ page: OneDriveSample.Children, previous: [EngineItem]) {
        let items = page.merging(into: previous)
        listing = Listing(route: route, items: items, lyricsLinks: MusicLyricsLinks(listing: items, source: .connection))
        nextSamplePage = page.nextLink
    }

    private func retrySamplePage() {
        guard let nextSamplePage, let previous = currentListing?.items,
              !Task.isCancelled, model.allowsFolderRoute(location) else { return }
        do {
            let page = try model.oneDriveChildren(location: location, path: path, nextLink: nextSamplePage)
            setSampleListing(page, previous: previous)
            samplePageFailed = false
        } catch is CancellationError {
            return
        } catch {
            // Keep route, rows, selection and the exact continuation for retry.
            samplePageFailed = true
        }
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
        guard model.allowsFolderRoute(location) else { return }
        if sample {
            guard !loading, failure == nil, !item.isDir, items.contains(item) else { return }
            samplePreviewItem = item
        } else {
            viewer.open(item, location: location, directory: path, siblings: visible)
        }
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

/// The dock keeps selection actions visible without squeezing labels at narrow
/// widths or putting them behind another menu at accessibility text sizes.
struct FileSelectionActions<Transfers: View, Other: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder var transfers: () -> Transfers
    @ViewBuilder var other: () -> Other

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            stacked
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    transfers()
                    Spacer(minLength: 8)
                    other()
                }
                stacked
            }
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 0) {
            transfers()
            other()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
