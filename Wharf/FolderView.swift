import Darwin
import SwiftUI
import QuickLook
import UniformTypeIdentifiers

struct FolderView: View {
    /// A route can survive editing a connection or replacing a picked folder.
    /// Rows and pending confirmations belong to the binding that listed them.
    private struct Source: Equatable {
        let route: FolderRoute
        var connection: Connection?
        var folder: PickedFolder?
        // A secret-only edit can change the account without changing the visible route.
        var revision: UUID?
    }

    private struct Deletion {
        let source: Source
        let targets: [EngineItem]
        let batch: Bool
        var snapshot: FolderSelection

        var title: String {
            targets.count == 1 ? "Delete “\(targets[0].name)”?" : "Delete \(targets.count) Items?"
        }
    }

    private struct Listing {
        let source: Source
        let items: [EngineItem]
        let lyricsLinks: MusicLyricsLinks
    }

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    let location: LocationRef
    let path: String
    var highlightedName: String? = nil
    var revealDownloadedFile: Bool = false
    /// A request from Browse Folders applies to this visit, never the saved preference.
    var libraryKind: MediaKind? = nil
    @AccessibilityFocusState(for: .voiceOver) private var downloadedFileFocused: Bool
    @State private var didFocusDownloadedFile = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.pushFolder) private var pushFolder
    @State private var selecting = false
    @State private var selection = FolderSelection()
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
    @State private var playlistRequest: PlaylistTrackRequest?
    @State private var playlistReceipt: PlaylistReceipt?
    @State private var showTransfers = false
    @State private var renameItem: EngineItem?
    @State private var deleting: Deletion?
    @State private var editConnection: Connection?
    @State private var renameText = ""
    @State private var media = FolderMediaState()
    @State private var listWidth: CGFloat = 0
    /// A grid row's width inside the List's insets (0 until measured).
    @State private var gridWidth: CGFloat = 0
    @State private var visibleCache = FolderVisibleCache()
    /// The revealed/highlighted row stops standing out after the next interaction.
    @State private var highlightCleared = false
    /// The row glyph's slot grows with its text style so it never overflows
    /// onto the selection mark or past the leading margin (spec §6.14).
    @ScaledMetric(relativeTo: .title2) private var glyphSlot: CGFloat = 32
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
    private var source: Source {
        switch location {
        case .connection(let id): Source(route: route, connection: model.connections.first { $0.id == id }, revision: model.placeRevisions[location])
        case .folder(let id): Source(route: route, folder: model.pickedFolders.first { $0.id == id }, revision: model.placeRevisions[location])
        default: Source(route: route)
        }
    }
    private var currentListing: Listing? { listing?.source == source ? listing : nil }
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
    /// Filtered and sorted once per change of the listing, search or sort,
    /// not on every body evaluation.
    private var visible: [EngineItem] {
        visibleCache.rows(route: route, items: items, lyricsLinks: musicLyricsLinks, query: query,
                          key: model.sortKey, direction: model.sortDirection)
    }
    private var local: Bool { if case .connection = location { return false }; return true }

    private var selectionDirectory: URL? { local ? try? localDirectory() : nil }
    private var canAct: Bool { currentListing != nil && !loading && failure == nil && !deletingBatch }
    private var selectedItems: [EngineItem] { presentedItems.filter(selection.contains) }
    private var selectedCount: Int { presentedMediaKind == .music ? selectedItems.count : selection.count }
    private var selectableVisible: [EngineItem] { googleDriveSample ? visible.filter { !$0.isDir && !isGoogleDoc($0) } : visible }
    private func showsSelection(_ item: EngineItem) -> Bool {
        selecting && (!googleDriveSample || (!item.isDir && !isGoogleDoc(item)))
    }
    private var selectedFiles: [EngineItem] { selectedItems.filter { !$0.isDir } }
    private var offersDownload: Bool { viewer.canDownload(from: location) }
    private var canDownloadSelection: Bool {
        offersDownload && canAct && !selection.isEmpty &&
            selectedItems.count == selection.count && selectedItems.allSatisfy { !$0.isDir && !isGoogleDoc($0) }
    }
    private var useGrid: Bool {
        !revealDownloadedFile && media.current(fallback: model.layout) == .grid && !dynamicTypeSize.isAccessibilitySize
    }
    /// Grid, Photos and Videos: tiles side by side in lines (Music and List
    /// are rows).
    private var tiledLayout: Bool {
        if let kind = presentedMediaKind, !visible.isEmpty { return kind != .music }
        return useGrid
    }
    /// The side margin a List row has at this width.
    private var rowMargin: CGFloat { TiledLayoutListRow.margin(width: listWidth) }
    private var gridRows: [FolderGrid.Row] {
        FolderGrid.rows(visible, columns: FolderGrid.columns(width: gridWidth > 0 ? gridWidth : listWidth - 40))
    }
    /// Grid lines are built lazily, so a highlighted tile is scrolled to by its line.
    private func scrollID(for name: String) -> String {
        guard useGrid, presentedMediaKind == nil || visible.isEmpty,
              let row = gridRows.first(where: { $0.items.contains { $0.name == name } }) else { return name }
        return FolderGrid.lineID(row)
    }

    /// A List row has one context menu, its first view's, and lifts as a
    /// whole: with a line of tiles in one row, long-pressing any tile showed
    /// the first tile's menu, so Get Info, Rename, Move, Share and Delete
    /// acted on the wrong item. Tiled layouts therefore scroll in a lazy
    /// stack, where each tile owns its menu and lifts alone; List and Music
    /// keep the List.
    @ViewBuilder
    private func rowContainer<Rows: View>(@ViewBuilder _ rows: () -> Rows) -> some View {
        if tiledLayout {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) { rows() }
            }
        } else {
            List { rows() }
        }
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
                        Label("Download…", systemImage: "arrow.down.to.line").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(!canDownloadSelection)
                }
                if !sample {
                    Button {
                        planSelection(action: "copy")
                    } label: {
                        Text("Copy To…").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(!canAct || selectedFiles.isEmpty)
                }
            } other: {
                if !sample {
                    Menu {
                        Button("Move To…") { planSelection(action: "move") }.disabled(!canAct || selectedFiles.isEmpty)
                        Button("Delete", role: .destructive) { prepareDeletion(selectedItems, batch: true) }
                            .disabled(!canAct || selectedItems.isEmpty)
                    } label: {
                        Text("More").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(deletingBatch)
                }
            }
        }
    }

    var body: some View {
        if !model.allowsFolderRoute(location) {
            WharfEmptyState(Text("Connection Unavailable"), systemImage: "folder") { EmptyView() }
        } else if model.isEmail(location) {
            if let connection = model.emailConnection(for: location) {
                EmailFolderView(connection: connection, path: path).id(route)
            } else {
                // A stale route must not open the fixture or the generic file browser.
                WharfEmptyState(Text("Connection Unavailable"), systemImage: "folder") { EmptyView() }
            }
        } else if model.isTelegram(location) {
            TelegramFolderView(location: location, path: path, highlightedName: highlightedName)
        } else {
            ordinaryBody
        }
    }

    private var ordinaryBody: some View {
        ScrollViewReader { proxy in
        rowContainer {
            if let failure, !items.isEmpty {
                // Stale rows stay listed under the error: one row, not the overlay.
                // Each action has its own hit area inside the row.
                WharfInlineErrorRow(title: Text(failure.title), message: Text(failure.message)) {
                    failureActionsLayout {
                        Button("Try Again") { Task { await reload() } }
                            .buttonStyle(.wharfRowAction)
                        if let connection = editableConnection(for: failure) {
                            Button("Edit Connection") { editConnection = connection }
                                .buttonStyle(.wharfRowAction)
                        }
                    }
                }
                .tiledLayoutRow()
                Text("Previously loaded files. Refresh to check availability.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    .tiledLayoutRow()
            }
            if (oneDriveSample || googleDriveSample), failure == nil, currentListing != nil {
                Text("You can’t save files to this location.")
                    .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    .tiledLayoutRow()
            }
            if selecting {
                Section {
                    Text("\(selectedCount) Selected").font(.headline)
                        .tiledLayoutRow()
                    Button {
                        selection.toggle(selectableVisible, directory: selectionDirectory)
                    } label: {
                        Text(selectableVisible.allSatisfy { selection.contains($0) } && !selectableVisible.isEmpty ? "Deselect All" : "Select All")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.wharfRowAction)
                    .disabled(deletingBatch || selectableVisible.isEmpty)
                    .tiledLayoutRow()
                    if !sample && selectedItems.contains(where: \.isDir) {
                        Text("Copy and move apply to selected files only. Selected folders can be deleted; folder copies and moves aren't available.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                            .tiledLayoutRow()
                    }
                }
            }
            if let operationStatus { Text(operationStatus).font(.footnote).tiledLayoutRow() }
            if let kind = presentedMediaKind, !visible.isEmpty {
                mediaSections(kind, proxy: proxy)
            } else if useGrid {
                // One lazy stack item per grid line, so only the lines on
                // screen are built; together they look like one grid.
                ForEach(gridRows) { row in
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: FolderGrid.minimum), spacing: FolderGrid.spacing, alignment: .top)], spacing: FolderGrid.spacing) {
                        ForEach(row.items) { item in itemControl(item, grid: true).id(rowKey(item)) }
                    }
                    .padding(.top, row.isFirst ? 12 : 0)
                    .padding(.bottom, row.isLast ? 12 : FolderGrid.spacing)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
                    .padding(.horizontal, 20)
                    .id(FolderGrid.lineID(row))
                }
            } else {
                ForEach(visible) { item in itemControl(item, grid: false).id(rowKey(item)) }
            }
            if currentListing != nil && samplePageFailed {
                Section {
                    WharfInlineErrorRow(title: Text(googleDriveSample ? GoogleDriveSample.listingTitle : OneDriveSample.listingTitle),
                                        message: googleDriveSample ? Text(DropboxSample.errorDetail) : nil) {
                        if googleDriveSample {
                            Button("Try Again") { Task { await retryGooglePages() } }
                                .buttonStyle(.wharfRowAction)
                                .accessibilityIdentifier("google-drive-sample-list-retry")
                        } else {
                            Button("Try Again") { retrySamplePage() }
                                .buttonStyle(.wharfRowAction)
                        }
                    }
                    .tiledLayoutRow()
                }
            }
        }
        .environment(\.tiledLayout, tiledLayout)
        .environment(\.tiledRowMargin, rowMargin)
        // Loading, error, empty and no-results states sit centred over the list,
        // not in a row (spec §3.4). Outside a List row every button is its own
        // tap target, so Try Again never also fires Edit Connection.
        .wharfEmptyState(when: listState != nil, listIsEmpty: !listHasRows) { listStateView }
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
            if !loading, let highlightedName { proxy.scrollTo(scrollID(for: highlightedName), anchor: .center) }
        }
        }

        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reload() }
        .task(id: source) {
            media.begin(model: model, location: location, path: path, directory: sample, libraryKind: libraryKind)
            await reload()
        }
        .onChange(of: source) { _, _ in
            selecting = false; selection = FolderSelection(); deleting = nil
            renameItem = nil; transferPlan = nil
            playlistRequest = nil; playlistReceipt = nil
        }
        .onChange(of: selecting) { _, selecting in if selecting { highlightCleared = true } }
        .onChange(of: query) { _, _ in highlightCleared = true }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if selecting { Button("Done") { selecting = false; selection = FolderSelection() }.disabled(deletingBatch) }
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
        .copyDestinationSheet($transferPlan, receipt: $playlistReceipt)
        .playlistTrackSheet($playlistRequest, receipt: $playlistReceipt)
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .sheet(item: $editConnection, onDismiss: { Task { await reload() } }) { connection in EditConnectionView(connection: connection) }
        .onChange(of: model.transfers.filter { $0.state == "completed" }.map(\.id)) { old, new in
            let completed = Set(new).subtracting(old)
            for job in model.transfers where completed.contains(job.id) {
                selection.completed(job, in: route)
                deleting?.snapshot.completed(job, in: route)
            }
            Task { await reloadAfterMutation() }
        }
        .onChange(of: viewer.editorClosures) { Task { await reloadAfterMutation() } }
        .alert("Rename", isPresented: Binding(get: { renameItem != nil }, set: { if !$0 { renameItem = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") { let item = renameItem; renameItem = nil; if let item { Task { await rename(item) } } }
            Button("Cancel", role: .cancel) { renameItem = nil }
        }
        .confirmationDialog(deleting?.title ?? "Delete", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let request = deleting
                deleting = nil
                if let request { Task { await delete(request) } }
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            if deleting?.batch == true {
                Text("This permanently deletes the selected items and any contained files from “\(model.title(for: location))”.")
            } else {
                Text("This permanently deletes the item and any contained files from “\(model.title(for: location))”.")
            }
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


    private var listState: FolderListState? {
        FolderListState.resolve(loading: loading, failed: failure != nil, hasItems: !items.isEmpty,
                                visibleEmpty: visible.isEmpty, pageFailed: samplePageFailed, searching: !query.isEmpty)
    }

    /// Whether the List above shows any row; mirrors its conditions.
    private var listHasRows: Bool {
        (failure != nil && !items.isEmpty)
            || ((oneDriveSample || googleDriveSample) && failure == nil && currentListing != nil)
            || selecting || operationStatus != nil || !visible.isEmpty
            || (currentListing != nil && samplePageFailed)
    }

    @ViewBuilder
    private var listStateView: some View {
        switch listState {
        case .loading:
            ProgressView { Text("Loading Files…").foregroundStyle(WharfColor.mutedForeground) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failure:
            if let failure {
                WharfEmptyState(failure.title, systemImage: "exclamationmark.triangle", description: Text(failure.message)) {
                    Button("Try Again") { Task { await reload() } }
                        .buttonStyle(FolderPrimaryInlineStyle())
                    if let connection = editableConnection(for: failure) {
                        Button("Edit Connection") { editConnection = connection }
                            .wharfSecondaryButton()
                    }
                }
            }
        case .empty:
            WharfEmptyState(Text("This Folder Is Empty"), systemImage: "folder") {
                if !sample {
                    Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; showNewFolder = true }
                        .labelStyle(.titleAndIcon).wharfSecondaryButton()
                }
            }
        case .noResults:
            WharfEmptyState(Text("No Results"), systemImage: "magnifyingglass",
                            description: Text("No items in this folder match “\(query)”.")) { EmptyView() }
        case nil:
            EmptyView()
        }
    }

    /// Edit Connection is offered for a saved connection whose failure asks for it.
    private func editableConnection(for failure: ListingPresentation) -> Connection? {
        guard failure.offerEdit, case .connection(let id) = location else { return nil }
        return model.connections.first(where: { $0.id == id })
    }

    /// Row actions side by side, stacked at accessibility sizes.
    private func failureActionsLayout<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 24))
        return layout { content() }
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
            isSelected: { selection.contains($0) }, toggle: toggle,
            open: { item, queue in viewer.open(item, location: location, directory: path, siblings: queue) },
            play: { viewer.playFolder($0, location: location, directory: path) },
            // Music rows already own the visible playlist command. Reuse
            // their verified metadata for Copy, not another local probe.
            actions: { itemActions($0, musicRow: kind == .music) },
            otherRow: { itemControl($0, grid: false).id($0.name) },
            options: { ViewOptionsMenu(state: media, items: items, fallback: model.layout) { listSortPickers } }
        )
    }

    @ViewBuilder
    private func playlistAction(_ draft: LocalPlaylistTrack?) -> some View {
        if let draft, canAct, !selecting {
            PlaylistTrackActions(title: draft.title) { destination in
                guard canAct, !selecting else { return }
                playlistRequest = PlaylistTrackRequest(destination: destination,
                    track: draft.canStartPlaylistDraft(in: model) ? draft : nil)
            }
        }
    }

    @ViewBuilder
    private func itemActions(_ item: EngineItem, draft: LocalPlaylistTrack? = nil, musicRow: Bool = false) -> some View {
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
                playlistAction(draft)
                if EditorRoute.file(for: item, location: location, directory: path) != nil { Button("Edit") { open(item) } }
                PlaybackQueueActions(playback: viewer.playback, file: FileRef(item, location: location, directory: path), name: item.name)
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
                Button("Copy To…") {
                    var plan = TransferPlan(action: "copy", name: item.name, source: location, sourceDirectory: path)
                    if canAct, !selecting, location == .local, items.contains(item) {
                        let file = FileRef(item, location: location, directory: path)
                        if musicRow, let details = media.store.slot(for: item).details {
                            plan.playlistTrack = model.localPlaylists.track(for: file, version: details.playlistVersion,
                                title: details.title, artist: details.artist, duration: details.duration)
                        } else if let draft {
                            if draft.canStartPlaylistDraft(in: model) { plan.playlistTrack = draft }
                        } else {
                            // Copy may be tapped while this row is still loading.
                            // Pin the selected file now, never a later replacement.
                            plan.pendingPlaylistSource = FilePlaylistSource.Selection(file, in: model)
                        }
                    }
                    transferPlan = plan
                }
                Button("Move To…") { transferPlan = TransferPlan(action: "move", name: item.name, source: location, sourceDirectory: path) }
                if local, let url = try? localDirectory().appendingPathComponent(item.name) { ShareLink(item: url) }
            }
            Button("Rename") { renameText = item.name; renameItem = item }
            Button("Get Info") { infoItem = item }
            Button("Delete", role: .destructive) { prepareDeletion([item], batch: false) }.disabled(!canAct)
        }
    }

    private func rename(_ item: EngineItem) async {
        let change = FileText.Change.rename(item.name)
        if let problem = NameRules.problem(for: renameText) { operationError = OperationProblem(change, problem); return }
        do {
            try await model.mutate(op: "rename", location: location, path: joined(item.name), newPath: renameText, isDir: item.isDir)
            selection.remove(item)
            await reload()
        } catch {
            operationError = OperationProblem(change, FileText.change(error, fallback: "The item couldn't be renamed. Check the name and your access to this location."))
        }
    }

    private func prepareDeletion(_ targets: [EngineItem], batch: Bool) {
        guard canAct, !targets.isEmpty else { return }
        var snapshot = batch ? selection : FolderSelection()
        if !batch { snapshot.toggle(targets, directory: selectionDirectory) }
        deleting = Deletion(source: source, targets: targets, batch: batch, snapshot: snapshot)
    }

    @ViewBuilder
    private func itemControl(_ item: EngineItem, grid: Bool) -> some View {
        HStack(spacing: 0) {
            if showsSelection(item) {
                Button { toggle(item) } label: { controlLabel(item, grid: grid) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection.contains(item) ? [.isSelected] : [])
            } else if item.isDir {
                let route = FolderRoute(location: location, path: (oneDriveSample || googleDriveSample) ? item.path : joined(item.name))
                if grid || tiledLayout, let pushFolder {
                    // Outside a List row a plain button pushes the folder (and
                    // a List row opens every NavigationLink in it on a tap).
                    Button { pushFolder(route) } label: { controlLabel(item, grid: grid) }
                        .buttonStyle(.plain)
                        .modifier(TilePreviewShape(active: grid))
                        .contextMenu { itemActions(item) }
                } else {
                    NavigationLink(value: route) { controlLabel(item, grid: grid) }
                        .contextMenu { itemActions(item) }
                }
            } else {
                let openButton = Button { open(item) } label: { controlLabel(item, grid: grid) }
                    .buttonStyle(.plain)
                    .modifier(TilePreviewShape(active: grid))
                    .modifier(FilePlaylistMenu(file: FileRef(item, location: location, directory: path),
                                               listing: reloadID) { draft in
                        itemActions(item, draft: draft)
                    } actions: { draft in
                        playlistAction(draft)
                    })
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
        .tiledLayoutRowSeparator(!grid && tiledLayout, leading: rowTextLeading(item))
        .listRowBackground(grid ? nil : rowBackground(item))
        .background { itemBackground(item, grid: grid) }
        .disabled(deletingBatch)
    }

    /// A tile, or a row laid out as a List row's when the folder is tiled.
    private func controlLabel(_ item: EngineItem, grid: Bool) -> some View {
        itemLabel(item, grid: grid)
            .modifier(TiledLayoutListRow(active: !grid && tiledLayout, chevron: item.isDir && !showsSelection(item)))
    }

    /// A tile's highlight or selection wash; a row's outside a List.
    @ViewBuilder
    private func itemBackground(_ item: EngineItem, grid: Bool) -> some View {
        if grid { rowBackground(item).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous)) }
        else if tiledLayout { rowBackground(item) }
    }

    /// Where a list row's name starts, for its separator outside a List.
    private func rowTextLeading(_ item: EngineItem) -> CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return rowMargin }
        return rowMargin + (showsSelection(item) ? 44 + 12 : 0) + glyphSlot + 12
    }

    private func isHighlighted(_ item: EngineItem) -> Bool { !highlightCleared && highlightedName == item.name }

    /// Selected rows get a light accent wash; the highlighted (revealed) row a
    /// stronger one plus a 3 pt leading accent bar (spec §6.3).
    @ViewBuilder
    private func rowBackground(_ item: EngineItem) -> some View {
        if isHighlighted(item) {
            WharfColor.accent.opacity(0.12)
                .overlay(alignment: .leading) { WharfColor.accent.frame(width: 3) }
        } else if selection.contains(item) {
            WharfColor.accent.opacity(0.09)
        } else {
            Color.clear
        }
    }

    private func itemLabel(_ item: EngineItem, grid: Bool) -> some View {
        VStack(spacing: 4) {
            if grid {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: isGoogleDoc(item) ? "doc.text" : FileText.symbol(for: item))
                        .font(.largeTitle).foregroundStyle(item.isDir ? WharfColor.accent : WharfColor.mutedForeground)
                        .frame(maxWidth: .infinity).frame(height: 80)
                        .accessibilityHidden(true)
                    if showsSelection(item) { selectionMark(item) }
                }
                // Color.primary, not .primary: inside a folder's button or link
                // the hierarchical style can resolve to the tint (blue names).
                Text(item.name).font(.subheadline).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center).foregroundStyle(Color.primary)
                if isGoogleDoc(item) { Text("Google Doc").font(.caption).foregroundStyle(WharfColor.mutedForeground) }
            } else if dynamicTypeSize.isAccessibilitySize {
                // At accessibility sizes the glyph (and, when selecting, the
                // mark) share a line above the name, so the name gets the full
                // row width and wraps between words, not mid-word ("Docu-/ments
                // Only" beside the grown glyph slot). The mark keeps its own
                // 44 pt slot beside the glyph, never over it.
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        if showsSelection(item) { selectionMark(item) }
                        rowGlyph(item)
                        Spacer(minLength: 0)
                    }
                    rowText(item)
                }
                .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            } else {
                HStack(alignment: .center, spacing: 12) {
                    if showsSelection(item) { selectionMark(item) }
                    rowGlyph(item).frame(width: glyphSlot)
                    rowText(item)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 64)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.name)
        .accessibilityValue(isGoogleDoc(item) ? String(localized: "Google Doc") : "\(FileSort.kind(item)), \(FileText.metadata(for: item))")
        .accessibilityIdentifier("google-drive-sample-item-\(item.path.split(separator: "/").last.map(String.init) ?? "")", isEnabled: googleDriveSample)
    }

    private func rowGlyph(_ item: EngineItem) -> some View {
        Image(systemName: isGoogleDoc(item) ? "doc.text" : FileText.symbol(for: item))
            .font(.title2)
            .foregroundStyle(item.isDir ? WharfColor.accent : WharfColor.mutedForeground)
            .accessibilityHidden(true)
    }

    private func rowText(_ item: EngineItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.name).font(.body).foregroundStyle(Color.primary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
            let metadata = isGoogleDoc(item) ? String(localized: "Google Doc") : FileText.metadata(for: item)
            if !metadata.isEmpty { Text(metadata).font(.footnote).foregroundStyle(WharfColor.mutedForeground).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1) }
        }
    }

    /// Its own leading slot (at least 44 pt, wider when the mark grows with
    /// the text size), 12 pt before the glyph; never drawn over it.
    private func selectionMark(_ item: EngineItem) -> some View {
        WharfSelectionMark(selected: selection.contains(item))
            .frame(minWidth: 44, minHeight: 44)
    }

    private func toggle(_ item: EngineItem) {
        highlightCleared = true
        guard !deletingBatch, items.contains(item) else { return }
        selection.toggle([item], directory: selectionDirectory)
    }

    private func planSelection(action: String, intent: TransferIntent? = nil) {
        guard canAct, !sample || (intent == .download && canDownloadSelection) else { return }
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

    private func delete(_ request: Deletion) async {
        guard !deletingBatch, request.source == source else { return }
        deletingBatch = true
        defer { deletingBatch = false }
        // Never let confirmation authorize a new occupant of an old path.
        // Re-list after confirmation; a failed or superseded check is not proof.
        let check = UUID()
        await reload(request: check)
        let targets = request.targets
        guard !Task.isCancelled, reloadID == check, failure == nil, currentListing?.source == request.source,
              !request.batch || targets.allSatisfy(selection.contains),
              request.snapshot.validates(targets, in: presentedItems, directory: selectionDirectory) else {
            let change = FileText.Change.deleteFailure(targets.map(\.name)) ?? .deleteItems(targets.count)
            operationError = OperationProblem(change, String(localized: "Wharf couldn’t verify the selected items. Check the folder and try again."))
            return
        }
        var failed: [EngineItem] = []
        var denied = false
        var count = 0
        for item in targets {
            guard !Task.isCancelled, request.source == source, reloadID == check,
                  request.snapshot.isCurrent(item, directory: selectionDirectory) else {
                failed.append(item)
                continue
            }
            do {
                try await model.mutate(op: "delete", location: location, path: joined(item.name), isDir: item.isDir)
                selection.remove(item)
                count += 1
            } catch {
                if !request.batch {
                    operationError = OperationProblem(.delete(item.name), FileText.change(error, fallback: "The item couldn't be deleted. Check your access to this location."))
                    return
                }
                failed.append(item)
                if FileText.isRefused(error) { denied = true }
            }
        }
        await reload()
        if request.batch {
            let status = "\(count) items deleted."
            operationStatus = status
            // Spoken once when it appears (spec §4.6), not as a changing value.
            AccessibilityNotification.Announcement(status).post()
        }
        if !failed.isEmpty {
            let names = failed.map(\.name)
            let reason = denied ? FileText.readOnlyLocation : "Check your access and try again."
            let change = FileText.Change.deleteFailure(names) ?? .deleteItems(names.count)
            let retained = failed.allSatisfy(selection.contains) ? " These items remain selected." : ""
            operationError = OperationProblem(change, "Couldn't delete: \(names.joined(separator: ", ")).\(retained) \(reason)")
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

    private func reload(request: UUID = UUID()) async {
        let requestedSource = source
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
                guard reloadID == request, !Task.isCancelled, requestedSource == source, model.allowsFolderRoute(location) else { return }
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
            guard reloadID == request, !Task.isCancelled, requestedSource == source, model.allowsFolderRoute(location) else { return }
            setListing(items, complete: true)
            failure = nil
            if !sample { await media.listed(items, fallback: model.layout) }
        } catch {
            guard reloadID == request, !Task.isCancelled, requestedSource == source, model.allowsFolderRoute(location) else { return }
            failure = sample
                ? ListingPresentation(title: oneDriveSample ? OneDriveSample.listingTitle : DropboxSample.errorTitle, message: DropboxSample.errorDetail,
                                      offerEdit: false, offerGoUp: false, offerRetry: true, detail: nil)
                : FileText.listing(error, name: model.title(for: location), isConnection: !local)
        }
    }

    private func setListing(_ items: [EngineItem], complete: Bool) {
        let links = MusicLyricsLinks(listing: items, source: local ? .local : .connection)
        listing = Listing(source: source, items: items, lyricsLinks: links)
        if !selection.isEmpty {
            selection.reconcile(with: items, complete: complete, directory: selectionDirectory)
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
                setListing(pager.items, complete: pager.finished)
                samplePageFailed = false
                if !pager.finished { await Task.yield() }
            } catch is CancellationError {
                return
            } catch {
                googlePager = pager
                if currentListing == nil {
                    setListing([], complete: false)
                }
                samplePageFailed = true
                return
            }
        }
    }

    private func setSampleListing(_ page: OneDriveSample.Children, previous: [EngineItem]) {
        setListing(page.merging(into: previous), complete: page.nextLink == nil)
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
        highlightCleared = true
        if sample {
            guard !loading, failure == nil, !item.isDir, items.contains(item) else { return }
            samplePreviewItem = item
        } else {
            viewer.open(item, location: location, directory: path, siblings: visible)
        }
    }

    private func importFiles(_ result: Result<[URL], Error>) async {
        // A picker failure has no file to name; the system picker already said why.
        guard let urls = try? result.get(), !urls.isEmpty else { return }
        guard let directory = try? localDirectory() else {
            operationError = OperationProblem(title: String(localized: "Upload from Files"),
                                              message: String(localized: "Wharf couldn’t access the file or folder."))
            return
        }
        let destination = source
        let outcome = await FolderImport.run(urls, into: directory) {
            if destination == source { await reload() }
        }
        guard destination == source else { return }
        operationStatus = outcome.summary
        if outcome.details.isEmpty {
            AccessibilityNotification.Announcement(outcome.summary).post()
        } else {
            operationError = OperationProblem(title: outcome.summary, message: outcome.details)
        }
    }
}

struct FolderImport {
    private(set) var added = 0
    private(set) var failed: [String] = []
    private(set) var skipped: [String] = []

    var summary: String {
        var groups: [String] = []
        if added > 0 { groups.append(String(localized: "\(added) added")) }
        if !skipped.isEmpty { groups.append(String(localized: "\(skipped.count) skipped")) }
        if !failed.isEmpty { groups.append(String(localized: "\(failed.count) failed")) }
        return groups.joined(separator: ", ") + "."
    }

    var details: String {
        let conflicts = skipped.map { String(localized: "Skipped “\($0)”. An item with that name already exists.") }
        let errors = failed.map { String(localized: "Couldn’t add “\($0)”.") }
        return (conflicts + errors).joined(separator: "\n")
    }

    @MainActor
    static func run(_ urls: [URL], into directory: URL, reload: () async -> Void) async -> Self {
        let outcome = await Task.detached(priority: .userInitiated) {
            var result = Self()
            for url in urls {
                let name = url.lastPathComponent
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let target = directory.appending(path: name, directoryHint: .notDirectory)
                do {
                    // copyItem never replaces an existing destination, including
                    // one just created by a previous item in this same batch.
                    try FileManager.default.copyItem(at: url, to: target)
                    result.added += 1
                } catch CocoaError.fileWriteFileExists {
                    result.skipped.append(name)
                } catch {
                    result.failed.append(name)
                }
            }
            return result
        }.value
        if outcome.added > 0 { await reload() }
        return outcome
    }
}

/// The full listing record (including the opaque path, kind and version),
/// not just a reusable display name. On disk, also pin the selected object:
/// a replacement can have the same size and second-resolution modification time.
struct FolderSelection {
    private enum Identity: Equatable {
        case listed
        case local(DownloadFileIdentity)

        init?(_ item: EngineItem, directory: URL?) {
            guard let directory else { self = .listed; return }
            let url = directory.appending(path: item.name, directoryHint: .notDirectory)
            var info = stat()
            guard url.withUnsafeFileSystemRepresentation({ path in
                guard let path else { return false }
                return Darwin.lstat(path, &info) == 0
            }), (info.st_mode & mode_t(S_IFMT)) == mode_t(item.isDir ? S_IFDIR : S_IFREG) else { return nil }
            self = .local(DownloadFileIdentity(device: info.st_dev, inode: info.st_ino,
                                               changedSeconds: Int64(info.st_ctimespec.tv_sec),
                                               changedNanoseconds: Int64(info.st_ctimespec.tv_nsec)))
        }
    }

    private var entries: [EngineItem: Identity] = [:]
    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    func contains(_ item: EngineItem) -> Bool { entries[item] != nil }
    mutating func remove(_ item: EngineItem) { entries[item] = nil }

    mutating func toggle(_ items: [EngineItem], directory: URL?) {
        if items.allSatisfy(contains) {
            for item in items { remove(item) }
        } else {
            for item in items where !contains(item) { entries[item] = Identity(item, directory: directory) }
        }
    }

    /// Never infer absence from search results or an unfinished page sequence.
    mutating func reconcile(with listing: [EngineItem], complete: Bool, directory: URL?) {
        guard complete, !entries.isEmpty else { return }
        let current = Set(listing)
        entries = entries.filter { current.contains($0.key) && $0.value == Identity($0.key, directory: directory) }
    }

    /// Invalidate known moves/replacements even if the refresh fails or the
    /// server already lists an indistinguishable new entry at that path.
    mutating func completed(_ job: TransferJob, in route: FolderRoute) {
        guard job.state == "completed", !entries.isEmpty else { return }
        if job.action == "move", job.source == route.location,
           job.sourcePath == (route.path.isEmpty ? job.name : route.path + "/" + job.name) {
            entries = entries.filter { $0.key.name != job.name }
        }
        if job.replace, job.destination == route.location, job.destinationDirectory == route.path {
            entries = entries.filter { $0.key.name != job.destinationName }
        }
    }

    func isCurrent(_ item: EngineItem, directory: URL?) -> Bool {
        guard let identity = entries[item] else { return false }
        return identity == Identity(item, directory: directory)
    }

    /// After Delete is confirmed, every original target must still resolve
    /// unambiguously before performing even the first mutation.
    func validates(_ targets: [EngineItem], in listing: [EngineItem], directory: URL?) -> Bool {
        let names = Set(targets.map(\.name))
        guard !targets.isEmpty, names.count == targets.count else { return false }
        let matches = listing.filter { names.contains($0.name) }
        return matches.count == targets.count && Set(matches) == Set(targets) && targets.allSatisfy {
            isCurrent($0, directory: directory)
        }
    }
}

/// Which state covers the folder list (spec §3.4), or `nil` when the rows
/// speak for themselves. An error over stale rows is an inline row instead.
enum FolderListState: Equatable {
    case loading, failure, empty, noResults

    static func resolve(loading: Bool, failed: Bool, hasItems: Bool, visibleEmpty: Bool,
                        pageFailed: Bool, searching: Bool) -> FolderListState? {
        if loading && !hasItems { return .loading }
        if failed && !hasItems { return .failure }
        if !loading && !failed && !pageFailed && visibleEmpty { return searching ? .noResults : .empty }
        return nil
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

/// `.wharfPrimaryInline` with the same 44 pt capsule, inside a 48 pt hit and
/// accessibility frame. Centred in the error state, the bare 44 pt button
/// landed on a fractional y and was reported 43.7 pt tall.
private struct FolderPrimaryInlineStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        WharfPrimaryButtonStyle(width: .intrinsic, minHeight: 44).makeBody(configuration: configuration)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
    }
}

/// A failed change: an action title and the reason.
private struct OperationProblem {
    let title: String
    let message: String

    init(_ change: FileText.Change, _ message: String) {
        self.init(title: change.failureTitle, message: message)
    }

    init(title: String, message: String) {
        self.title = title
        self.message = message
    }
}

/// Play Next and Add to Queue in a folder item's menu. It observes playback
/// itself, so the folder screen doesn't redraw on every playback tick.
private struct PlaybackQueueActions: View {
    @ObservedObject var playback: PlaybackController
    let file: FileRef
    let name: String

    var body: some View {
        if playback.isActive && !playback.isOfflinePlayback && ViewerRouter.isPlayable(name) {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { playback.playNext(file) }
            Button("Add to Queue", systemImage: "text.append") { playback.addToQueue(file) }
        }
    }
}

/// The folder's filtered, sorted items, kept between body evaluations. The
/// body asks for them several times, and AppModel publishes (transfer
/// progress, for one) far more often than the listing, search or sort change.
@MainActor
final class FolderVisibleCache {
    private struct Key: Equatable {
        let route: FolderRoute
        let items: [EngineItem]
        /// Music hides linked lyrics; the links come with the listing's items.
        let hidesLinkedLyrics: Bool
        let query: String
        let sortKey: SortKey
        let direction: SortDirection
    }

    private var key: Key?
    private var cached: [EngineItem] = []
    /// How many times the rows were worked out (tests).
    private(set) var computations = 0

    func rows(route: FolderRoute, items: [EngineItem], lyricsLinks: MusicLyricsLinks?, query: String,
              key sortKey: SortKey, direction: SortDirection) -> [EngineItem] {
        let key = Key(route: route, items: items, hidesLinkedLyrics: lyricsLinks != nil, query: query,
                      sortKey: sortKey, direction: direction)
        if key == self.key { return cached }
        let presented = lyricsLinks?.visibleItems(in: items) ?? items
        cached = FileSort.apply(presented.filter { query.isEmpty || $0.name.localizedStandardContains(query) },
                                key: sortKey, direction: direction)
        self.key = key
        computations += 1
        return cached
    }
}

/// The tiled layouts' lines (folder Grid, Photos, Videos, a Telegram chat's
/// Grid). Each line is one lazy stack item, so only the lines on screen are
/// built; together they look like one grid.
enum FolderGrid {
    static let minimum: CGFloat = 104
    static let spacing: CGFloat = 16

    /// A line of tiles. Its identity is its section and every tile in it, in
    /// order, so a line whose tiles change is a new line. Keyed by its first
    /// tile alone, a line kept its identity when photos moved between months
    /// as their capture dates arrived, and the lazy stack reused the old view:
    /// tiles showed twice, in the wrong month and order, until the folder was
    /// opened again.
    struct Line<Item: Identifiable>: Identifiable where Item.ID == String {
        let id: String
        let items: [Item]
        let isFirst: Bool
        let isLast: Bool
    }

    typealias Row = Line<EngineItem>

    /// Columns an adaptive grid item (104 pt minimum, 16 pt spacing) fits in `width`.
    static func columns(width: CGFloat) -> Int {
        max(1, Int(((width + spacing) / (minimum + spacing)).rounded(.down)))
    }

    static func lineID(_ row: Row) -> String { "grid-line:" + row.id }

    /// `items` in lines of `columns`; `section` keeps lines in different
    /// sections (months) apart.
    static func chunks<Item: Identifiable>(_ items: [Item], columns: Int, section: String = "") -> [Line<Item>] where Item.ID == String {
        let size = max(1, columns)
        let starts = Array(stride(from: 0, to: items.count, by: size))
        return starts.enumerated().map { index, start in
            let line = Array(items[start..<min(start + size, items.count)])
            return Line(id: lineKey(section: section, ids: line.map(\.id)), items: line,
                        isFirst: index == 0, isLast: index == starts.count - 1)
        }
    }

    static func rows(_ items: [EngineItem], columns: Int) -> [Row] { chunks(items, columns: columns) }

    /// NUL can't occur in a path or an ID, so different lines never share a key.
    private static func lineKey(section: String, ids: [String]) -> String {
        ([section] + ids).joined(separator: "\u{0}")
    }
}

extension EnvironmentValues {
    /// The folder lays tiles out in lines and scrolls in a lazy stack, not a List.
    @Entry var tiledLayout = false
    /// A List row's side margin, for rows in a tiled layout's lazy stack
    /// (TiledLayoutListRow.margin).
    @Entry var tiledRowMargin: CGFloat = 16
}

extension View {
    /// A List row's insets and separator for a row in a tiled layout's
    /// lazy stack; unchanged in a List. `separator: false` for a row whose
    /// List separator is hidden.
    func tiledLayoutRow(separator: Bool = true) -> some View { modifier(TiledLayoutRowInsets(separator: separator)) }

    /// An item row's separator outside a List, from `leading` (where its
    /// name starts) to the row's trailing margin.
    func tiledLayoutRowSeparator(_ active: Bool, leading: CGFloat) -> some View {
        modifier(TiledLayoutRowSeparator(active: active, leading: leading))
    }
}

private struct TiledLayoutRowInsets: ViewModifier {
    var separator = true
    @Environment(\.tiledLayout) private var tiled
    @Environment(\.tiledRowMargin) private var margin
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        if tiled {
            content
                .padding(.horizontal, margin)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottom) {
                    if separator { TiledLayoutListRow.separator(leading: margin, trailing: margin, scale: displayScale) }
                }
        } else {
            content
        }
    }
}

/// A grid tile lifts on a rounded platter, the shape of its highlight.
struct TilePreviewShape: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active {
            content.contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            content
        }
    }
}

/// An item row (Photos' and Videos' Other Items, a chat's List rows in a
/// tiled layout) laid out as a List row would be: the List's side margins,
/// height and folder chevron, across the full width. Apply it inside the
/// row's button label, so the whole row is the tap target, the
/// accessibility frame and the lifted preview, as a List row is.
struct TiledLayoutListRow: ViewModifier {
    let active: Bool
    let chevron: Bool
    @Environment(\.tiledRowMargin) private var margin

    /// A List row's side margins: 16 pt on narrower iPhones, 20 pt on wider
    /// ones and on iPad.
    static func margin(width: CGFloat) -> CGFloat { width >= 414 ? 20 : 16 }

    static func separator(leading: CGFloat, trailing: CGFloat, scale: CGFloat) -> some View {
        Rectangle().fill(Color(.separator))
            .frame(height: 1 / scale)
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    func body(content: Content) -> some View {
        if active {
            HStack(spacing: 8) {
                content
                if chevron {
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(.tertiaryLabel))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, margin)
            .padding(.vertical, 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        } else {
            content
        }
    }
}

private struct TiledLayoutRowSeparator: ViewModifier {
    let active: Bool
    let leading: CGFloat
    @Environment(\.tiledRowMargin) private var margin
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        if active {
            content.overlay(alignment: .bottom) {
                TiledLayoutListRow.separator(leading: leading, trailing: margin, scale: displayScale)
            }
        } else {
            content
        }
    }
}
