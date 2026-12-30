import Combine
import SwiftUI
import UniformTypeIdentifiers
import WharfTelegram

/// Telegram's folders are a thin native file browser. Row identity and every
/// operation use the adapter's opaque peer/message route, never a display name.
struct TelegramFolderView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    let location: LocationRef
    let path: String
    var highlightedName: String?

    init(location: LocationRef, path: String, highlightedName: String? = nil) {
        self.location = location
        self.path = path
        self.highlightedName = highlightedName
        let isChat = (try? TelegramScope(path: path))?.isChat ?? false
        _media = State(initialValue: isChat ? FolderMediaState() : FolderMediaState(directory: location, path: path))
    }

    @State private var rows: [TelegramRow] = []
    /// Only the accepted unfiltered tracks, not every search result.
    @State private var listedMusic: [TelegramRow] = []
    @State private var next: TelegramCursor?
    @State private var loading = true
    @State private var paging = false
    @State private var problem: TelegramProblem?
    @State private var pageProblem: TelegramProblem?
    @State private var requestID = UUID()
    @State private var tabLoad: Task<Void, Never>?
    @State private var query = ""
    @State private var rootByName = false
    /// The root's folder tab (build 5 §2) and the account's folders.
    @State private var tab: TelegramTab = .all
    @State private var folders: [TelegramDialogFilter] = []
    @State private var retryPage = false
    @State private var retryRefresh = false
    @State private var pendingQuery: String?
    @State private var sortKey: SortKey = .date
    @State private var sortDirection: SortDirection = .descending
    /// Telegram folders' Automatic fallback; folders open in Grid (rev. 1.2.1 §1).
    private let layout = BrowserLayout.grid
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var transferPlan: TransferPlan?
    @State private var playlistRequest: PlaylistTrackRequest?
    @State private var playlistReceipt: PlaylistReceipt?
    @State private var fileListing: (BrowseRoute, TelegramListingRequest)?
    @State private var musicSave = TelegramCacheAction()
    @State private var deferredSendRefresh: UUID?
    @State private var downloadCheck: Task<Void, Never>?
    @State private var downloadProblem: DownloadProblem?
    @State private var downloadProtected: Set<String> = []
    @State private var info: TelegramRow?
    @State private var showTransfers = false
    @State private var reconnect: Connection?
    @State private var showingImporter = false
    @State private var importTarget: BrowseRoute?
    @State private var pickedURLs: [URL] = []
    @State private var confirmSend = false
    @State private var sendProblem: TelegramProblem?
    @State private var sending = false
    @State private var readOnly = false
    @State private var media: FolderMediaState
    @State private var listWidth: CGFloat = 0
    /// A chat Grid line's width, for how many tiles each line holds.
    @State private var gridWidth: CGFloat = 0
    /// The list row selection mark (title3 circle), for a separator's start.
    @ScaledMetric(relativeTo: .title3) private var selectionMarkWidth: CGFloat = 22
    @State private var visible = VisibleChats()
    @State private var viewportHeight: CGFloat = 0

    private var scope: TelegramScope { (try? TelegramScope(path: path)) ?? .root }
    private var title: String { model.telegramTitle(location: location, path: path) }
    private var isChat: Bool { scope.isChat }
    private var selectInMenu: Bool { dynamicTypeSize.isAccessibilitySize && !selecting }
    private var isSaved: Bool { model.telegramCachedChat(location, path: path)?.kind == .savedMessages }
    private var grid: Bool { isChat && media.current(fallback: layout) == .grid && !dynamicTypeSize.isAccessibilitySize }
    /// A chat's Grid, Photos and Videos: tiles side by side in lines (List
    /// and Music are rows).
    private var tiledLayout: Bool {
        guard isChat else { return false }
        if let kind = media.mediaKind, !displayed.isEmpty { return kind != .music }
        return grid
    }
    /// Chat directories: the saved List or Grid, List at accessibility sizes.
    private var directoryGrid: Bool {
        !isChat && media.isDirectory && DirectoryView.effective(saved: media.choice, accessibilitySize: dynamicTypeSize.isAccessibilitySize) == .grid
    }
    private var tabKey: String? { model.telegramConnectionID(location).map(TelegramFolderTabs.key) }
    private var showsTabs: Bool { scope == .root && TelegramFolderTabs.showsRow(folders) }
    private var browseRoute: BrowseRoute {
        BrowseRoute(route: FolderRoute(location: location, path: path), session: model.telegramBrowseSession(location))
    }

    private struct BrowseRoute: Hashable {
        let route: FolderRoute
        let session: TelegramBrowseSession?
    }

    private struct DownloadProblem {
        let title: String
        let message: String
    }
    private var selectedFolder: TelegramDialogFilter? {
        guard case .folder(let id) = tab else { return nil }
        return folders.first { $0.id == id }
    }
    private var directory: TelegramChatListScope? {
        switch scope {
        case .root: selectedFolder.map(TelegramChatListScope.folder) ?? .main
        case .archived: .archived
        default: nil
        }
    }
    private var rootEmpty: TelegramEmptyRoot? {
        guard scope == .root, query.isEmpty else { return nil }
        return TelegramEmptyRoot.select(folder: selectedFolder?.title, loaded: rows, finished: !loading && next == nil, failed: problem != nil || pageProblem != nil)
    }
    private var displayed: [TelegramRow] {
        if isChat {
            let candidates: [TelegramRow]
            if media.mediaKind == .music, !selecting, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                candidates = TelegramMusicSearch.merge(server: fileListing?.1.serverQuery == query ? rows : [],
                                                       listed: listedMusic, query: query)
            } else { candidates = rows }
            let current = candidates.filter { $0.item.audio?.binding?.isCurrent() != false }
            let sorted = FileSort.apply(current.map(\.item), key: sortKey, direction: sortDirection)
            let byID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return sorted.compactMap { byID[$0.path] }
        }
        let filtered = TelegramFolderTabs.search(rows, query: query)
        switch scope {
        case .root:
            // An archive container alone isn't evidence of a chat.
            let root = rootEmpty == .noChats ? filtered.filter { $0.kind != .archived } : filtered
            return TelegramFolderTabs.order(root, tab: tab, byName: rootByName)
        case .archived: return rootByName ? TelegramOrdering.root(filtered, byName: true) : filtered
        default: return filtered
        }
    }
    private var selectedRows: [TelegramRow] {
        guard hasCurrentFileListing, !selection.isEmpty, selection.isDisjoint(with: downloadProtected) else { return [] }
        return TelegramFileSelection.targets(selection, in: displayed)
    }
    private var hasCurrentFileListing: Bool {
        isChat && !loading && problem == nil && fileListing?.0 == browseRoute && fileListing?.1 == listingRequest()
    }
    private var canDownloadSelection: Bool {
        guard hasCurrentFileListing, downloadCheck == nil, !selection.isEmpty else { return false }
        let targets = selectedRows
        return !targets.isEmpty && targets.allSatisfy { downloadMedia(in: $0) != nil }
    }
    private var items: [EngineItem] { displayed.map(\.item) }
    private var searchPrompt: String {
        if !isChat { return String(localized: "Search Chats") }
        return scope.isTopic ? String(localized: "Search This Topic") : String(localized: "Search This Chat")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Outside both scroll views: the system's top-edge material can
            // cover a safeAreaBar and the first row in Dark appearance.
            if showsTabs {
                TelegramFolderTabBar(folders: folders, selection: tab) { choose($0) }
                    .padding(.bottom, 8)
                    .zIndex(1)
            }
            // At most a 200 ms cross-fade; instant with Reduce Motion. Each
            // layout has its own reader, so the anchor never targets the outgoing one.
            ZStack {
                if directoryGrid {
                    ScrollViewReader { proxy in
                        chatGrid
                            .onAppear { keepFirstVisibleChat(proxy, grid: true) }
                            .onChange(of: tab) { if scope == .root { proxy.scrollTo(DirectoryStart.top, anchor: .top) } }
                    }
                        .transition(.opacity)
                } else {
                    ScrollViewReader { proxy in
                        Group {
                            if scope == .root { rootChatList } else { list }
                        }
                        .onAppear { keepFirstVisibleChat(proxy, grid: false) }
                        .onChange(of: tab) { if scope == .root { proxy.scrollTo(DirectoryStart.top, anchor: .top) } }
                    }
                    .transition(.opacity)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: directoryGrid)
            // Problem and empty states sit centred over the list, not in a row.
            // With a problem the list shows no rows at all.
            .wharfEmptyState(when: problem != nil, listIsEmpty: true) {
                if let problem {
                    TelegramProblemPane(problem: problem, retry: retryListing, signIn: openSignIn)
                }
            }
            .wharfEmptyState(when: showsEmptyState, listIsEmpty: displayed.isEmpty) { emptyOverlay }
        }
        .background(Color(.systemBackground))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            guard !loading, !paging else { return }
            await reload(refresh: true, retry: true)
        }
        .task(id: browseRoute) {
            clear()
            guard model.telegramBrowseSession(location) != nil else {
                problem = .init(kind: .signIn)
                return
            }
            if scope == .root {
                folders = model.telegramCachedFolders(location)
                tab = TelegramFolderTabs.resolve(stored: tabKey.flatMap { UserDefaults.standard.string(forKey: $0) }, folders: folders)
            }
            restoreRows()
            media.begin(model: model, location: location, path: path, initial: isChat ? .grid : .list, directory: !isChat)
            await reload()
        }
        // Discovery is independent of the ordinary list. A remembered folder
        // is already in the same-account cache; a late discovery never selects it.
        .task(id: browseRoute) {
            guard scope == .root, let session = browseRoute.session,
                  !model.telegramHasFolderDefinitions(session) else { return }
            await refreshFolders(session: session, refresh: false, retry: false)
        }
        .onChange(of: query) { _, value in if isChat { pendingQuery = value } }
        .task(id: pendingQuery) {
            guard isChat, let value = pendingQuery else { return }
            do {
                try await Task.sleep(for: .milliseconds(350))
                try Task.checkCancellation()
                guard value == query else { return }
                // Query changes never trigger another list of chats.
                await reload()
            } catch { }
        }
        .onChange(of: completedSends) { before, after in
            if !after.isSubset(of: before) { refreshAfterSend() }
        }
        .onChange(of: musicSave.busy) { _, busy in
            if !busy, deferredSendRefresh == requestID { refreshAfterSend() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramSignedOut)) { notification in
            if let id = notification.object as? UUID, model.telegramConnectionID(location) == id {
                clear(); problem = .init(kind: .signIn)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramImagesCleared)) { _ in
            if isChat { media.store.clearTelegramMusicArtwork() }
        }
        .onReceive(NotificationCenter.default.publisher(for: TelegramAudioRendition.invalidated).receive(on: DispatchQueue.main)) { _ in
            guard isChat else { return }
            rows.removeAll { $0.item.audio?.binding?.isCurrent() == false }
            listedMusic.removeAll { $0.item.audio?.binding?.isCurrent() == false }
        }
        .toolbar {
            // At AX sizes leave space for the chat name. Done stays in the bar.
            if problem == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    if isChat {
                        ViewOptionsButton(state: media, items: items, fallback: layout, listSort: { sortPickers }, ownsSort: false)
                    } else {
                        ViewOptionsButton(state: media, items: [], fallback: .list, listSort: { EmptyView() }, allowedChoices: DirectoryView.choices)
                    }
                }
            }
            if isChat && problem == nil && !selectInMenu {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? "Done" : "Select") {
                        if selecting { selecting = false; selection = [] } else { selecting = true }
                    }
                    .frame(minHeight: 44)
                }
            }
            if scope != .root || tab == .all {
                ToolbarItem(placement: .topBarTrailing) { options }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BrowserDock(query: $query, prompt: searchPrompt, showTransfers: $showTransfers) {
                if selecting && isChat && problem == nil {
                    let selectable = TelegramFileSelection.ids(in: rows)
                    let allSelected = !selectable.isEmpty && selection == selectable
                    let command = TelegramFileSelection.command(allSelected: allSelected, morePages: next != nil)
                    FileSelectionActions {
                        Button {
                            guard canDownloadSelection else { return }
                            beginDownload(selectedRows, selectionIDs: selection)
                        } label: {
                            Label("Download…", systemImage: "arrow.down.to.line").frame(minHeight: 44)
                        }
                        .disabled(!canDownloadSelection)
                        Button {
                            transferPlan = makePlan(selectedRows)
                        } label: {
                            Text("Copy To…").frame(minHeight: 44)
                        }
                        .disabled(selectedRows.isEmpty)
                    } other: {
                        Text("\(selection.count) Selected").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                        Button {
                            selection = allSelected ? [] : selectable
                        } label: {
                            Text(verbatim: command.label).frame(minHeight: 44)
                        }
                        .accessibilityHint(Text(verbatim: command.hint))
                        .disabled(!hasCurrentFileListing || selectable.isEmpty)
                    }
                }
                if tiledLayout, let file = musicSave.file {
                    TelegramCacheStatus(action: musicSave, file: file, compact: true)
                }
                if downloadCheck != nil {
                    ProgressView("Checking Download…").font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .copyDestinationSheet($transferPlan, receipt: $playlistReceipt)
        .playlistTrackSheet($playlistRequest, receipt: $playlistReceipt)
        .onChange(of: transferPlan?.id) { _, id in if id != nil { downloadCheck?.cancel() } }
        .sheet(item: $info) { row in
            TelegramInfoView(row: row, chat: title, connectionName: model.title(for: location),
                             copyRestricted: row.copyRestricted(downloadProtected: downloadProtected))
        }
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .sheet(item: $reconnect, onDismiss: { Task { await reload() } }) { connection in EditConnectionView(connection: connection) }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { importTarget = nil; return }
            guard importTarget == browseRoute else {
                importTarget = nil
                sendProblem = .init(kind: .accountNotVerified)
                return
            }
            pickedURLs = urls
            confirmSend = true
        }
        .confirmationDialog(sendTitle, isPresented: $confirmSend, titleVisibility: .visible) {
            Button(pickedURLs.count == 1 ? "Send File" : "Send \(pickedURLs.count) Files") { Task { await sendPickedFiles() } }
            Button("Cancel", role: .cancel) { pickedURLs = []; importTarget = nil }
        } message: {
            Text(isSaved ? "This sends the selected files to Saved Messages in your Telegram account." : "This sends the selected files as documents in “\(model.telegramDestinationSummary(location: location, path: path))”. People who can read this chat can access them.")
            if !isSaved { Text("From your Telegram account.") }
        }
        .alert(sendProblem?.title ?? "Couldn't Send", isPresented: Binding(get: { sendProblem != nil }, set: { if !$0 { sendProblem = nil } })) {
            // Acknowledges the reported outcome; dismissing cannot cancel an admitted send.
            Button("OK", role: .cancel) { sendProblem = nil }
        } message: { Text(sendProblem?.message() ?? "") }
        .alert(downloadProblem?.title ?? "", isPresented: Binding(get: { downloadProblem != nil }, set: { if !$0 { downloadProblem = nil } })) {
            Button("OK", role: .cancel) { downloadProblem = nil }
        } message: { Text(downloadProblem?.message ?? "") }
        .modifier(TelegramCachePresentation(action: musicSave))
        .onChange(of: browseRoute) { _, _ in musicSave.reset() }
        .onChange(of: listingRequest()) { _, _ in if musicSave.busy { musicSave.reset() } }
        .onDisappear { downloadCheck?.cancel(); tabLoad?.cancel() }
        .disabled(sending)
    }

    /// A List row has one context menu, its first view's, and lifts as a
    /// whole: with a line of tiles in one row, long-pressing any tile showed
    /// the first tile's menu, so Copy To, Share and Get Info acted on the
    /// wrong file. A chat's tiled layouts therefore scroll in a lazy stack,
    /// where each tile owns its menu and lifts alone; List, Music and chat
    /// directories keep the List.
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

    private var list: some View {
        rowContainer {
            if problem == nil {
                status
                if isChat, let kind = media.mediaKind, !displayed.isEmpty {
                    mediaSections(kind)
                } else if isChat {
                    mediaContent
                } else {
                    if case .topics = scope, !displayed.isEmpty {
                        Section { chatRows } header: { WharfSectionHeader("Topics") }
                    } else {
                        chatRows
                    }
                }
                pageFooter.tiledLayoutRow(separator: false)
            }
        }
        .environment(\.tiledLayout, tiledLayout)
        .environment(\.tiledRowMargin, rowMargin)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .coordinateSpace(name: "telegram-directory")
    }

    private enum DirectoryStart: Hashable { case top }

    private var directoryStart: some View {
        Color.clear.frame(height: 0).id(DirectoryStart.top).accessibilityHidden(true)
    }

    /// List's navigation-linked rows get extra platform padding on iOS 27
    /// even with zero vertical insets. Lay out the root rows explicitly so
    /// their 56-point label actually determines separator-to-separator pitch.
    private var rootChatList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                directoryStart
                if problem == nil {
                    status
                    ForEach(displayed) { row in
                        NavigationLink(value: FolderRoute(location: location, path: row.item.path)) {
                            HStack(spacing: 8) {
                                TelegramChatLabel(row: row, location: location)
                                Image(systemName: "chevron.forward")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.leading, 20)
                            .padding(.trailing, 16)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(Color(.separator))
                                .frame(height: 1 / displayScale)
                                .padding(.leading, 76)
                                .padding(.trailing, 16)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .contextMenu { chatActions(row) }
                        .id(row.id)
                        .onGeometryChange(for: Bool.self) { [viewportHeight] geometry in
                            let bounds = geometry.frame(in: .named("telegram-directory"))
                            return bounds.maxY > 0 && bounds.minY < viewportHeight
                        } action: { visible.report(row.id, grid: false, visible: $0) }
                        .onDisappear { visible.report(row.id, grid: false, visible: false) }
                        .task { await prefetchIfNeeded(row) }
                    }
                    pageFooter.padding(.horizontal, 20)
                }
            }
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 1
        } action: { _, scrolled in visible.reportScroll(scrolled, grid: false) }
        .scrollEdgeEffectHidden(true, for: .top)
        .clipped()
        .coordinateSpace(name: "telegram-directory")
    }

    /// Chat directories in Grid: unboxed tiles, adaptive 104 pt columns (build 5 §4).
    private var chatGrid: some View {
        ScrollView {
            VStack(spacing: 0) {
                if scope == .root { directoryStart }
                if problem == nil {
                    status
                    if case .topics = scope, !displayed.isEmpty {
                        WharfSectionHeader("Topics")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20).padding(.top, 12)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 16, alignment: .top)], spacing: 16) {
                        ForEach(displayed) { row in
                            NavigationLink(value: FolderRoute(location: location, path: row.item.path)) {
                                TelegramChatLabel(row: row, location: location, tile: true)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { chatActions(row) }
                            .id(row.id)
                            .onGeometryChange(for: Bool.self) { [viewportHeight] geometry in
                                let bounds = geometry.frame(in: .named("telegram-directory"))
                                return bounds.maxY > 0 && bounds.minY < viewportHeight
                            } action: { visible.report(row.id, grid: true, visible: $0) }
                            .onDisappear { visible.report(row.id, grid: true, visible: false) }
                            .task { await prefetchIfNeeded(row) }
                        }
                    }
                    // 8 pt below the bar; the tab row brings its own 8 pt.
                    .padding(.horizontal, 20).padding(.top, showsTabs ? 0 : 8)
                    pageFooter.padding(.horizontal, 20)
                }
            }
            // The last tile ends clear of the dock.
            .padding(.bottom, 8)
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 1
        } action: { _, scrolled in visible.reportScroll(scrolled, grid: true) }
        .scrollEdgeEffectHidden(scope == .root, for: .top)
        .modifier(RootDirectoryClip(enabled: scope == .root))
        .coordinateSpace(name: "telegram-directory")
    }

    /// Read-only note and loading, shared by every layout. The empty
    /// states are the overlay (`emptyOverlay`).
    @ViewBuilder
    private var status: some View {
        if readOnly && isChat && !showsEmptyState {
            readOnlyNote.listRowSeparator(.hidden)
                .tiledLayoutRow(separator: false)
        }
        if loading && displayed.isEmpty {
            ProgressView(isChat ? "Loading Files…" : "Loading Chats…")
                .frame(maxWidth: .infinity, minHeight: 100)
                .listRowSeparator(.hidden)
                .tiledLayoutRow(separator: false)
        }
    }

    private var readOnlyNote: some View {
        Label("Read Only · You don't have permission to send files to this chat.", systemImage: "lock")
            .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
    }

    /// A finished listing with nothing to show. Saved Messages that didn't
    /// resolve gets no invented state; a failed listing shows its own problem.
    private var showsEmptyState: Bool {
        guard problem == nil, pageProblem == nil, !(loading && displayed.isEmpty) else { return false }
        return rootEmpty != nil || (!loading && displayed.isEmpty && next == nil)
    }

    @ViewBuilder
    private var emptyOverlay: some View {
        VStack(spacing: 0) {
            // The read-only note stays at the top, above the centred state.
            if readOnly && isChat {
                readOnlyNote
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 8)
            }
            if let empty = rootEmpty { rootEmptyState(empty) } else { emptyState }
        }
    }

    @ViewBuilder
    private var pageFooter: some View {
        if let pageProblem {
            // Keep already loaded rows usable, including on an expired deadline.
            WharfInlineErrorRow(title: pageProblem.waitUntil == nil ? Text("Couldn't Load More") : Text("Please Wait"),
                                message: Text(pageProblem.retryMessage)) {
                TelegramRetryButton(problem: pageProblem, retry: retryListing)
                    .buttonStyle(.wharfRowAction)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        } else if next != nil, directory != nil {
            if paging {
                ProgressView("Loading More…").frame(maxWidth: .infinity, minHeight: 44)
            } else if !loading {
                Button("Load More") { Task { await loadMore() } }
                    .buttonStyle(.wharfRowAction)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        } else if next != nil {
            ProgressView("Loading More…")
                .frame(maxWidth: .infinity, minHeight: 44)
                .task(id: next) { await loadMore() }
        }
    }

    @ViewBuilder
    private var chatRows: some View {
        ForEach(displayed) { row in
            NavigationLink(value: FolderRoute(location: location, path: row.item.path)) {
                TelegramChatLabel(row: row, location: location)
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 16))
            .listRowBackground(Color(.systemBackground))
            .contextMenu { chatActions(row) }
            .id(row.id)
            .onGeometryChange(for: Bool.self) { [viewportHeight] geometry in
                let bounds = geometry.frame(in: .named("telegram-directory"))
                return bounds.maxY > 0 && bounds.minY < viewportHeight
            } action: { visible.report(row.id, grid: false, visible: $0) }
            .onDisappear { visible.report(row.id, grid: false, visible: false) }
            .task { await prefetchIfNeeded(row) }
        }
    }

    @ViewBuilder
    private func chatActions(_ row: TelegramRow) -> some View {
        NavigationLink("Open", value: FolderRoute(location: location, path: row.item.path))
        Button("Get Info") { info = row }
    }

    /// The incoming layout keeps the first chat the other layout showed,
    /// from the same loaded rows; nothing reloads.
    private func keepFirstVisibleChat(_ proxy: ScrollViewProxy, grid: Bool) {
        guard !isChat, scope != .root || !visible.isCurrent(grid: grid) else { return }
        let id = visible.takeAnchor(entering: grid, order: displayed.map(\.id), requiresScroll: scope == .root)
        guard scope == .root || id != nil else { return }
        let shownTab = tab
        Task { @MainActor in
            await Task.yield()
            guard tab == shownTab, visible.isCurrent(grid: grid) else { return }
            if let id { proxy.scrollTo(id, anchor: .top) }
            else { proxy.scrollTo(DirectoryStart.top, anchor: .top) }
        }
    }

    @ViewBuilder
    private var mediaContent: some View {
        if sortKey == .date {
            let months = TelegramMonthSection.group(displayed)
            ForEach(months) { section in
                // A List leaves this space above each header; it scrolls away.
                if tiledLayout { SectionTopSpacing() }
                Section {
                    mediaRows(section.rows, section: section.id)
                } header: {
                    Text(section.title).font(.headline).foregroundStyle(Color.primary).textCase(nil)
                        .modifier(PinnedHeaderBackground(active: tiledLayout))
                        .accessibilityAddTraits(.isHeader)
                }
            }
        } else {
            mediaRows(displayed, section: "all")
        }
    }

    @ViewBuilder
    private func mediaRows(_ media: [TelegramRow], section: String) -> some View {
        if grid {
            // One lazy stack item per grid line, so only the lines on screen
            // are built; together they look like one grid.
            let lines = FolderGrid.chunks(media, columns: FolderGrid.columns(width: gridWidth > 0 ? gridWidth : listWidth - 40), section: section)
            ForEach(lines) { line in
                LazyVGrid(columns: [GridItem(.adaptive(minimum: FolderGrid.minimum), spacing: FolderGrid.spacing)], spacing: FolderGrid.spacing) {
                    ForEach(line.items) { row in
                        mediaControl(row, grid: true)
                            .task { await prefetchIfNeeded(row) }
                    }
                }
                .padding(.top, line.isFirst ? 12 : 0)
                .padding(.bottom, line.isLast ? 12 : FolderGrid.spacing)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
                .padding(.horizontal, 20)
                .id(line.id)
            }
        } else {
            ForEach(media) { row in
                mediaControl(row, grid: false)
                    .task { await prefetchIfNeeded(row) }
            }
        }
    }

    private func mediaControl(_ row: TelegramRow, grid: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if selecting { toggle(row) } else { viewer.open(row.item, location: location, directory: path, siblings: items) }
            } label: {
                TelegramMediaLabel(row: row, location: location, directory: path, grid: grid,
                                   selecting: selecting, selected: selection.contains(row.id))
                    .modifier(TiledLayoutListRow(active: !grid && tiledLayout, chevron: false))
            }
            .buttonStyle(.plain)
            // A tile lifts on a rounded platter, the shape of its highlight.
            .modifier(TilePreviewShape(active: grid))
            .contextMenu { rowActions(row) }
            .accessibilityActions {
                if !selecting {
                    saveActions(row)
                    playlistActions(row)
                }
            }
            if !tiledLayout {
                TelegramCacheStatus(action: musicSave, file: FileRef(row.item, location: location, directory: path))
            }
        }
        .tiledLayoutRowSeparator(!grid && tiledLayout, leading: mediaRowTextLeading)
        .id(row.id)
        .listRowBackground(highlightedName == row.item.name ? WharfColor.accent.opacity(0.09) : Color.clear)
        .background { mediaBackground(row, grid: grid) }
        .accessibilityAddTraits(selection.contains(row.id) ? [.isSelected] : [])
    }

    /// The highlighted file's wash outside a List: a tile's rounded, a row's
    /// full width (a List row draws it as its row background).
    @ViewBuilder
    private func mediaBackground(_ row: TelegramRow, grid: Bool) -> some View {
        if tiledLayout, highlightedName == row.item.name {
            if grid {
                WharfColor.accent.opacity(0.09).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                WharfColor.accent.opacity(0.09)
            }
        }
    }

    /// The side margin a List row has at this width.
    private var rowMargin: CGFloat { TiledLayoutListRow.margin(width: listWidth) }

    /// Where a row's name starts (selection mark, 32 pt tile), for its
    /// separator outside a List.
    private var mediaRowTextLeading: CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return rowMargin }
        return rowMargin + (selecting ? selectionMarkWidth + 12 : 0) + 32 + 12
    }

    private var options: some View {
        Menu {
            if isChat {
                if problem == nil && selectInMenu {
                    Button("Select Files", systemImage: "checkmark.circle") { selecting = true }
                }
                if !readOnly { Button("Send File from Files…", systemImage: "square.and.arrow.up") { beginImport() } }
                if media.mediaKind != .music, items.contains(where: { ViewerRouter.isPlayable($0.name) }) {
                    Button("Play Folder", systemImage: "play.fill") { viewer.playFolder(items, location: location, directory: path) }
                }
            } else {
                Picker("Sort By", selection: $rootByName) {
                    Text("Recent").tag(false)
                    Text("Name").tag(true)
                }
            }
        } label: { Image(systemName: "ellipsis.circle") }
        .accessibilityLabel("Folder Options")
    }

    @ViewBuilder
    private var sortPickers: some View {
        Picker("Sort By", selection: $sortKey) {
            ForEach(SortKey.allCases) { key in Text(key == .date ? "Date Sent" : key.label).tag(key) }
        }
        Picker("Order", selection: $sortDirection) {
            ForEach(SortDirection.allCases) { direction in Text(direction.label).tag(direction) }
        }
    }

    /// Photos, Videos or Music in Telegram's own order and thumbnails.
    private func mediaSections(_ kind: MediaKind) -> some View {
        let byID = Dictionary(displayed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sort = Binding<MediaSortState>(get: {
            var sort = media.sort
            sort.photoKey = sortKey == .date ? .date : .name
            sort.photoDirection = sortDirection
            return sort
        }, set: { media.sort = $0 })
        return MediaFolderSections(
            kind: kind, items: items, location: location, directory: path,
            handPicked: media.choice != .automatic, countKnown: next == nil, keepsIncomingOrder: true,
            store: media.store, width: listWidth, sort: sort, proxy: nil, selecting: selecting,
            isSelected: { selection.contains($0.path) },
            toggle: { item in if let row = byID[item.path] { toggle(row) } },
            open: { item, queue in viewer.open(item, location: location, directory: path, siblings: queue) },
            play: { viewer.playFolder($0, location: location, directory: path) },
            musicSave: musicSave,
            actions: { item in
                if let row = byID[item.path] { rowActions(row, includePlaylist: kind != .music) }
            },
            otherRow: { item in if let row = byID[item.path] { mediaControl(row, grid: false) } },
            options: { ViewOptionsMenu(state: media, items: items, fallback: layout, listSort: { sortPickers }, ownsSort: false) }
        )
    }

    private func rootEmptyState(_ empty: TelegramEmptyRoot) -> some View {
        WharfEmptyState(empty.title, systemImage: empty.symbol, description: Text(empty.message))
    }

    private var emptyState: some View {
        WharfEmptyState(emptyTitle, systemImage: !query.isEmpty ? "magnifyingglass" : (isChat ? "photo.on.rectangle" : "bubble.left.and.bubble.right"),
                        description: emptyDescription) {
            if isChat && !readOnly && query.isEmpty { Button("Send File from Files…") { beginImport() }.wharfSecondaryButton() }
        }
    }

    private var emptyDescription: Text? {
        if !query.isEmpty {
            return Text(scope.isTopic ? "No files in this topic match “\(query)”." : (isChat ? "No files in this chat match “\(query)”." : ""))
        } else if isSaved {
            return Text("Copy a file here to send it to Saved Messages.")
        } else if isChat {
            return Text("Photos, videos, audio and documents appear here. Text messages and stickers aren't shown.")
        } else if path.isEmpty {
            return Text("Your chats will appear here when Telegram returns them.")
        }
        return nil
    }

    private var emptyTitle: String {
        if !query.isEmpty { return String(localized: "No Results") }
        if isSaved { return String(localized: "No Files in Saved Messages") }
        if scope.isTopic { return String(localized: "No Files in This Topic") }
        if isChat { return String(localized: "No Files in This Chat") }
        if scope == .archived { return String(localized: "No Archived Chats") }
        return String(localized: "No Chats")
    }

    private var sendTitle: String {
        let chat = model.telegramDestinationSummary(location: location, path: path)
        if pickedURLs.count == 1 { return String(localized: "Send “\(pickedURLs.first?.lastPathComponent ?? "")” to “\(chat)”?") }
        return String(localized: "Send \(pickedURLs.count) Files to “\(chat)”?")
    }

    @ViewBuilder
    private func rowActions(_ row: TelegramRow, includePlaylist: Bool = true) -> some View {
        let protected = row.copyRestricted(downloadProtected: downloadProtected)
        Button("Open") { viewer.open(row.item, location: location, directory: path, siblings: items) }
        if includePlaylist { playlistActions(row) }
        saveActions(row)
        Button("Copy To…") { transferPlan = makePlan([row], fromRow: true) }.disabled(protected)
        Button("Share") { viewer.share(FileRef(row.item, location: location, directory: path)) }.disabled(protected)
        Button("Get Info") { info = row }
        if protected {
            Button("Can't Copy or Share", systemImage: "lock") { info = row }
        }
    }

    @ViewBuilder private func playlistActions(_ row: TelegramRow) -> some View {
        if let track = playlistTrack(for: row) {
            PlaylistTrackActions(title: track.title) { destination in
                // The listing or login may have changed while the menu was open.
                playlistRequest = PlaylistTrackRequest(destination: destination, track: playlistTrack(for: row))
            }
        }
    }

    private func playlistTrack(for row: TelegramRow) -> LocalPlaylistTrack? {
        // Music search can also surface accepted, still-current rows from the
        // unfiltered listing. Validate the whole row, not just its message ID.
        guard !selecting, row.item.audio?.allowsPlaylist == true, hasCurrentFileListing,
              rows.contains(row) || (media.mediaKind == .music && displayed.contains(row)),
              downloadMedia(in: row) != nil else { return nil }
        let file = FileRef(row.item, location: location, directory: path)
        guard let track = model.localPlaylists.track(for: file), track.isCurrent(in: model) else { return nil }
        return track
    }

    @ViewBuilder private func saveActions(_ row: TelegramRow) -> some View {
        if hasCurrentFileListing, rows.contains(row), downloadMedia(in: row) != nil {
            let file = FileRef(row.item, location: location, directory: path)
            if !selecting, let song = TelegramMusicSave(file: file, in: model) {
                Section {
                    if musicSave.busy, musicSave.matches(file, in: model) {
                        Button("Cancel Transfer", systemImage: "xmark.circle") { musicSave.cancel() }
                            .accessibilityLabel("Cancel Transfer for \(MusicTitle.display(metadata: file.audio?.title, filename: file.name))")
                    } else if song.isCached(in: model), song.existingRecording(in: model)?.isAutomaticTelegram != true {
                        Button(action: {}) {
                            Label("Ready to Play Offline", systemImage: "checkmark")
                            Text("Music → Cached Music")
                        }
                        .disabled(true)
                        .accessibilityLabel("Ready to Play Offline")
                        .accessibilityValue("In Cached Music under Music.")
                    } else {
                        Button {
                            guard !selecting, hasCurrentFileListing, rows.contains(row), downloadMedia(in: row) != nil,
                                  browseRoute.session == song.session else { return }
                            musicSave.start(song, in: model) { downloadProtected.insert(row.id) }
                        } label: {
                            Label("Cache for Offline Playback", systemImage: "headphones")
                            Text("Temporary copy in Cached Music")
                        }
                        .accessibilityIdentifier("telegram-music-cache")
                        .accessibilityLabel("Cache for Offline Playback")
                        .accessibilityHint("Saves a temporary copy you can play offline from Music. \(TelegramCacheAction.foregroundWarning)")
                        .disabled(musicSave.busy || (model.offlinePlayback.hasAdmittedWriter &&
                            model.automaticTelegramWriter?.claimed != false && !song.isCached(in: model)))
                    }
                    Button { beginDownload([row]) } label: {
                        Label("Download…", systemImage: "arrow.down.to.line")
                        if UIDevice.current.userInterfaceIdiom == .pad { Text("Keep a file in On My iPad") }
                        else { Text("Keep a file in On My iPhone") }
                    }
                    .accessibilityIdentifier("telegram-music-download")
                    .accessibilityLabel("Download…")
                    .accessibilityHint("Choose a folder for a file that stays when you clear the cache.")
                    .disabled(downloadCheck != nil)
                }
            } else {
                Button("Download…", systemImage: "arrow.down.to.line") { beginDownload([row]) }
                    .disabled(downloadCheck != nil)
            }
        }
    }

    private func toggle(_ row: TelegramRow) {
        guard row.kind == .file, !row.item.isDir, rows.contains(row) else { return }
        if selection.contains(row.id) { selection.remove(row.id) } else { selection.insert(row.id) }
    }

    /// The full opaque path must name a file in this chat/topic, not just a
    /// similarly named attachment. Keep using that exact path for the plan.
    private func downloadMedia(in row: TelegramRow) -> TelegramMediaID? {
        guard row.kind == .file, !downloadProtected.contains(row.id),
              model.canDownload(source: location, isDirectory: row.item.isDir, sourcePath: row.item.path, isProtected: row.protected),
              (row.item.path as NSString).deletingLastPathComponent == path,
              let route = try? TelegramRoute.decode(row.item.path), !route.topics,
              let message = route.media, message.folder == scope.folder else { return nil }
        if let audio = row.item.audio {
            guard let session = browseRoute.session, audio.allowsPlaylist,
                  model.telegramCachedChat(location, path: path)?.isProtected == false,
                  audio.matches(session: session, directory: path, handle: (row.item.path as NSString).lastPathComponent)
            else { return nil }
        }
        return message
    }

    private func beginDownload(_ targets: [TelegramRow], selectionIDs: Set<String>? = nil) {
        guard downloadCheck == nil, transferPlan == nil, let first = targets.first, hasCurrentFileListing,
              let session = browseRoute.session, let folder = scope.folder,
              Set(targets.map(\.id)).count == targets.count else { return }
        let currentRows = Set(rows)
        let messages = targets.compactMap { currentRows.contains($0) ? downloadMedia(in: $0) : nil }
        guard messages.count == targets.count else { return }
        let route = browseRoute
        let request = listingRequest()
        let stillCurrent = {
            !Task.isCancelled && self.transferPlan == nil && self.browseRoute == route && self.listingRequest() == request &&
                (selectionIDs.map { self.selecting && self.selection == $0 } ?? true)
        }
        downloadCheck = Task {
            defer { downloadCheck = nil }
            do {
                guard !model.offline else { throw TelegramError.network }
                // Listing rows expose chat protection, not the message's
                // no-forward flag. Only after a tap, check both using metadata.
                guard stillCurrent() else { return }
                let chat = try await model.telegramChat(session.connection, folder: folder)
                guard stillCurrent() else { return }
                guard !chat.isProtected else { throw TelegramError.protectedContent }
                let service = try await model.telegramService(session.connection)
                guard let owner = session.ownerID else { throw TelegramError.notSignedIn }
                var sourceFileNames: [String: String] = [:]
                var music: [String: TelegramMusicDownload.Source] = [:]
                for (row, message) in zip(targets, messages) {
                    guard stillCurrent() else { return }
                    let item: TelegramMediaItem
                    if row.item.audio != nil {
                        let song = try TelegramMusicDownload.Source(row.item, session: session, directory: path, model: model)
                        do { item = try await song.item(using: service) }
                        catch TelegramError.protectedContent {
                            if model.telegramBrowseSession(location) == session {
                                model.revokeTelegramMessage(session.connection, media: message)
                                if stillCurrent() { downloadProtected.insert(row.id) }
                            }
                            throw TelegramError.protectedContent
                        }
                        music[row.id] = song
                    } else {
                        item = try await service.item(message, expectedAccountID: owner)
                        guard item.audio == nil else { throw TelegramError.mediaUnavailable }
                    }
                    guard stillCurrent() else { return }
                    guard item.id == message else { throw TelegramError.mediaUnavailable }
                    if item.isProtected {
                        model.revokeTelegramMessage(session.connection, media: message)
                        downloadProtected.insert(row.id)
                        throw TelegramError.protectedContent
                    }
                    // Telegram can disambiguate the browser label for duplicate
                    // attachments. Download keeps their actual names so the
                    // destination picker can offer Keep Both or Skip.
                    let name = item.originalName.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? item.fileName
                    guard DownloadDestination.isComponent(name) else { throw TelegramError.mediaUnavailable }
                    sourceFileNames[row.id] = name
                }
                let sourcePaths = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.item.path) })
                transferPlan = TransferPlan(action: "copy", name: first.id, source: location, sourceDirectory: path,
                                            additionalNames: targets.dropFirst().map(\.id), sourcePaths: sourcePaths,
                                            sourceFileNames: sourceFileNames, intent: .download, telegramDownloadSession: session,
                                            telegramMusic: music)
            } catch {
                guard stillCurrent() else { return }
                let title = targets.count == 1
                    ? String(localized: "Couldn't Download “\(first.item.name)”")
                    : String(localized: "Couldn't Download \(targets.count) Files")
                downloadProblem = DownloadProblem(title: title, message: TelegramProblem.from(error).message())
            }
        }
    }

    private func makePlan(_ targets: [TelegramRow], fromRow: Bool = false) -> TransferPlan? {
        guard !targets.isEmpty, targets.allSatisfy({ !$0.protected && $0.item.audio?.allowsPlaylist != false && !downloadProtected.contains($0.id) }) else { return nil }
        var reserved: Set<String> = []
        var names: [String] = []
        var sourcePaths: [String: String] = [:]
        for row in targets {
            let name = reserved.contains(row.item.name) ? NameRules.keepBothName(original: row.item.name, existing: reserved) : row.item.name
            reserved.insert(name); names.append(name); sourcePaths[name] = row.item.path
        }
        var plan = TransferPlan(action: "copy", name: names[0], source: location, sourceDirectory: path,
                                additionalNames: Array(names.dropFirst()), sourcePaths: sourcePaths)
        if fromRow, targets.count == 1 { plan.playlistTrack = playlistTrack(for: targets[0]) }
        return plan
    }

    private func openSignIn() {
        guard let id = model.telegramConnectionID(location), let connection = model.connections.first(where: { $0.id == id }) else { return }
        reconnect = connection
    }

    /// A tab tap: remembered per account; rows already loaded show at once.
    private func choose(_ value: TelegramTab) {
        guard value != tab, let session = model.telegramBrowseSession(location) else { return }
        if let key = tabKey { UserDefaults.standard.set(value.storage, forKey: key) }
        tabLoad?.cancel()
        showTab(value)
        let token = requestID
        tabLoad = Task {
            guard requestID == token, model.telegramBrowseSession(location) == session else { return }
            await reload()
        }
    }

    private func showTab(_ value: TelegramTab, reusingRequest: Bool = false) {
        if tab != value { visible.reset() }
        tab = value
        if !reusingRequest { requestID = UUID() }
        selection = []
        loading = true; paging = false; problem = nil; pageProblem = nil
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { restoreRows() }
    }

    private func restoreRows() {
        guard let directory else { return }
        let known = model.telegramKnownPage(location, section: directory)
        rows = known?.rows ?? []
        next = known?.next
        retryPage = false; retryRefresh = false
    }

    private func refreshFolders(session: TelegramBrowseSession, refresh: Bool, retry: Bool) async {
        let original = requestID
        do {
            let fresh = try await model.refreshTelegramFolders(location, refresh: refresh, retry: retry)
            guard !Task.isCancelled, model.telegramBrowseSession(location) == session else { return }
            guard !(refresh || retry) || requestID == original else { return }
            let continuing = refresh || retry
            let before = selectedFolder
            folders = fresh
            if case .folder = tab, selectedFolder == nil {
                if let key = tabKey { UserDefaults.standard.removeObject(forKey: key) }
                showTab(.all, reusingRequest: continuing)
            } else if before != selectedFolder { showTab(tab, reusingRequest: continuing) }
            else { return }
            // A pull already owns the replacement page; discovery cannot
            // start a second request on behalf of a newly selected tab.
            if !continuing { await reload() }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, model.telegramBrowseSession(location) == session else { return }
            let reason = TelegramProblem.from(error)
            if reason.kind == .signIn { clear(); problem = reason }
            else if reason.waitUntil != nil { showFailure(reason) }
        }
    }

    private func showFailure(_ reason: TelegramProblem) {
        if reason.kind == .signIn { clear(); problem = reason }
        else if rows.isEmpty { problem = reason; pageProblem = nil }
        else { problem = nil; pageProblem = reason }
    }

    private func retryListing() {
        let token = requestID
        Task {
            guard requestID == token, !loading, !paging, problem != nil || pageProblem != nil else { return }
            if retryPage { await loadMore(retry: true) }
            else { await reload(refresh: retryRefresh, retry: true) }
        }
    }

    /// Downloading a file elsewhere or clearing history doesn't change this
    /// listing. A send to this exact chat can wait until a deliberate save
    /// finishes: replacing the listing earlier would cancel its request.
    private var completedSends: Set<String> {
        guard isChat else { return [] }
        return TelegramListingRequest.completedSends(model.transfers, to: location, path: path)
    }

    private func refreshAfterSend() {
        let id = requestID, route = browseRoute
        Task { @MainActor in
            guard id == requestID, route == browseRoute, route.session != nil else { return }
            if musicSave.busy { deferredSendRefresh = id; return }
            deferredSendRefresh = nil
            await reload()
        }
    }

    private func clear() {
        deferredSendRefresh = nil
        musicSave.reset()
        downloadCheck?.cancel(); tabLoad?.cancel(); tabLoad = nil
        fileListing = nil; downloadProtected = []; downloadProblem = nil
        listedMusic = []
        if isChat { media.store.clearTelegramMusicArtwork() }
        rows = []; next = nil; problem = nil; pageProblem = nil; selection = []; loading = false; paging = false
        folders = []; tab = .all; readOnly = false; pendingQuery = nil; retryPage = false; retryRefresh = false
        requestID = UUID()
    }

    private func listingRequest() -> TelegramListingRequest {
        TelegramListingRequest(id: requestID, tab: tab, scope: scope, query: query)
    }

    private func reload(refresh: Bool = false, retry: Bool = false) async {
        guard let session = model.telegramBrowseSession(location) else { return }
        requestID = UUID()
        if scope == .root, refresh || (retry && !model.telegramHasFolderDefinitions(session)) {
            let token = requestID
            loading = true; paging = false; problem = nil; pageProblem = nil
            await refreshFolders(session: session, refresh: refresh, retry: retry)
            guard requestID == token else { return }
            guard !Task.isCancelled, model.telegramBrowseSession(location) == session else { loading = false; return }
            if problem != nil || pageProblem != nil { loading = false; return }
        }
        let request = listingRequest()
        let folder = scope == .root ? selectedFolder : nil
        retryRefresh = refresh; retryPage = false
        loading = true; paging = false; problem = nil; pageProblem = nil
        if directory == nil { next = nil }
        defer { if requestID == request.id { loading = false } }
        do {
            let page = try await model.telegramPage(location: location, path: path, query: request.serverQuery ?? "", cursor: nil,
                                                    folder: folder, refresh: refresh, retry: retry,
                                                    isCurrent: { listingRequest() == request })
            try Task.checkCancellation()
            guard listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            // A chat search replaces the listing. Only an accepted replacement
            // may retire IDs; appending a page, sorting or a failed request must not.
            if isChat, !selection.isEmpty {
                selection.formIntersection(TelegramFileSelection.ids(in: page.rows))
            }
            if rows != page.rows { rows = page.rows }
            if request.serverQuery == "" { listedMusic = page.rows.filter(TelegramMusicSearch.isTrack) }
            fileListing = (browseRoute, request)
            next = page.next
            if directory != nil {
                problem = nil; pageProblem = nil
                if let wait = model.telegramDirectoryWait(location) { showFailure(wait) }
            }
            if request.serverQuery == "" { model.recordTelegramFiles(location, path: path, files: rows.map(\.item), complete: next == nil) }
            if isChat { await media.listed(rows.map(\.item), fallback: layout) }
            guard listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            readOnly = model.telegramCanSendMedia(location, path: path) == false
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            let mapped = TelegramProblem.from(error)
            if mapped.kind == .signIn { clear(); problem = mapped }
            else if directory != nil { showFailure(mapped) }
            else { rows = []; next = nil; problem = mapped }
            if isChat { model.forgetTelegramFiles(location, path: path) }
        }
    }

    private func loadMore(retry: Bool = false) async {
        guard let cursor = next, !paging, !loading, !isChat || hasCurrentFileListing,
              let session = model.telegramBrowseSession(location) else { return }
        let request = listingRequest()
        paging = true; pageProblem = nil; retryPage = true; retryRefresh = false
        defer { if requestID == request.id { paging = false } }
        do {
            let page = try await model.telegramPage(location: location, path: path, query: request.serverQuery ?? "", cursor: cursor,
                                                    folder: scope == .root ? selectedFolder : nil, retry: retry,
                                                    isCurrent: { listingRequest() == request })
            try Task.checkCancellation()
            guard listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            if directory != nil {
                rows = page.rows; next = page.next; retryPage = false
                pageProblem = model.telegramDirectoryWait(location)
                return
            }
            var existing = Set(rows.map(\.id))
            let additions = page.rows.filter { existing.insert($0.id).inserted }
            rows.append(contentsOf: additions)
            if request.serverQuery == "" { listedMusic.append(contentsOf: additions.filter(TelegramMusicSearch.isTrack)) }
            next = page.next
            if request.serverQuery == "" { model.recordTelegramFiles(location, path: path, files: rows.map(\.item), complete: next == nil) }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            let mapped = TelegramProblem.from(error)
            if mapped.kind == .signIn { clear(); problem = mapped } else { pageProblem = mapped }
        }
    }

    /// ~two screens before the end for a three-column grid or list.
    private func prefetchIfNeeded(_ row: TelegramRow) async {
        guard directory == nil, next != nil, pageProblem == nil, let index = displayed.firstIndex(where: { $0.id == row.id }),
              displayed.count - index <= (grid || directoryGrid ? 42 : 24) else { return }
        await loadMore()
    }

    private func beginImport() {
        importTarget = browseRoute
        showingImporter = true
    }

    private func sendPickedFiles() async {
        guard !pickedURLs.isEmpty, !sending else { return }
        sending = true
        defer { sending = false; pickedURLs = []; importTarget = nil }
        guard let target = importTarget, target == browseRoute, let session = target.session else {
            sendProblem = .init(kind: .accountNotVerified)
            return
        }
        do {
            try await model.sendToTelegram(pickedURLs, location: location, path: path, confirmed: session)
            showTransfers = true
        } catch { sendProblem = TelegramProblem.from(error) }
    }
}

enum TelegramFileSelection {
    static func command(allSelected: Bool, morePages: Bool) -> (label: String, hint: String) {
        if allSelected { return (String(localized: "Deselect All"), "") }
        if morePages {
            return (String(localized: "Select All Loaded Files"), String(localized: "Scroll to load more files, then select again."))
        }
        return (String(localized: "Select All"), "")
    }

    static func ids(in rows: [TelegramRow]) -> Set<String> {
        Set(rows.lazy.filter { $0.kind == .file && !$0.item.isDir }.map(\.id))
    }

    /// Resolving just the visible subset would silently copy fewer files than
    /// the count promised. Reject missing, ambiguous or restricted targets.
    static func targets(_ selection: Set<String>, in rows: [TelegramRow]) -> [TelegramRow] {
        let matches = rows.filter { selection.contains($0.id) }
        guard matches.count == selection.count, ids(in: matches) == selection,
              matches.allSatisfy({ !$0.protected }) else { return [] }
        return matches
    }
}

private struct RootDirectoryClip: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled { content.clipped() } else { content }
    }
}

/// Add matches already listed in Music without another Telegram query or
/// changing matching/ordering in Files or any other view.
enum TelegramMusicSearch {
    static func isTrack(_ row: TelegramRow) -> Bool { MediaKind.of(row.item) == .music }

    static func merge(server: [TelegramRow], listed: [TelegramRow], query: String) -> [TelegramRow] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return server }
        var seen = Set(server.map(\.id))
        return server + listed.filter { row in
            guard isTrack(row) else { return false }
            // Only actual listing fields participate, never display guesses.
            let fields: [String?] = [row.item.name, AudioTags.cleaned(row.item.audio?.title), AudioTags.cleaned(row.item.audio?.artist)]
            return fields.contains { $0?.localizedStandardContains(text) == true } && seen.insert(row.id).inserted
        }
    }
}

/// Local directory filters never change the underlying request. In-chat
/// media searches do, so their late results must still be rejected.
struct TelegramListingRequest: Equatable {
    let id: UUID
    let tab: TelegramTab
    let serverQuery: String?

    static func completedSends(_ jobs: [TransferJob], to location: LocationRef, path: String) -> Set<String> {
        Set(jobs.lazy.filter {
            $0.state == "completed" && $0.destination == location && $0.destinationDirectory == path
        }.map(\.id))
    }

    init(id: UUID, tab: TelegramTab, scope: TelegramScope, query: String) {
        self.id = id
        self.tab = tab
        serverQuery = scope.isChat ? query : nil
    }
}

/// Chats on screen in each directory layout. Not observed, so scrolling
/// doesn't redraw the screen. Once a layout appears, reports from the one
/// fading out are ignored, so its disappearing rows can't lose the anchor.
final class VisibleChats {
    private var shown: [Bool: Set<String>] = [:]
    private var current: Bool?
    private var scrolled: [Bool: Bool] = [:]

    func isCurrent(grid: Bool) -> Bool { current == grid }

    func reset() {
        shown.removeAll()
        scrolled.removeAll()
    }

    func reportScroll(_ didScroll: Bool, grid: Bool) {
        guard current == nil || current == grid else { return }
        scrolled[grid] = didScroll
    }

    func report(_ id: String, grid: Bool, visible: Bool) {
        guard current == nil || current == grid else { return }
        if visible { shown[grid, default: []].insert(id) } else { shown[grid]?.remove(id) }
    }

    /// The layout `grid` appeared. Returns the other layout's first visible
    /// chat in `order`; nil at the top or the first time. The other
    /// layout's record is cleared, so returning from a chat doesn't scroll again.
    func takeAnchor(entering grid: Bool, order: [String], requiresScroll: Bool = false) -> String? {
        let changingLayout = current == !grid
        current = grid
        let previous = shown[!grid] ?? []
        let didScroll = scrolled[!grid] == true
        shown[!grid] = nil
        scrolled[!grid] = nil
        if requiresScroll, !(changingLayout && didScroll) { return nil }
        guard let first = order.first(where: previous.contains), first != order.first else { return nil }
        return first
    }
}

private struct TelegramMonthSection: Identifiable {
    var id: String
    var title: String
    var rows: [TelegramRow]

    static func group(_ rows: [TelegramRow], calendar: Calendar = .current) -> [Self] {
        var result: [Self] = []
        for row in rows {
            let date = TelegramText.date(row.item)
            let parts = date.map { calendar.dateComponents([.year, .month], from: $0) }
            let key = parts.map { "\($0.year ?? 0)-\($0.month ?? 0)" } ?? "unknown"
            if result.last?.id == key { result[result.count - 1].rows.append(row) }
            else {
                result.append(Self(id: key, title: date?.formatted(.dateTime.month(.wide).year()) ?? "", rows: [row]))
            }
        }
        return result
    }
}

private struct TelegramMediaLabel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let row: TelegramRow
    let location: LocationRef
    let directory: String
    var grid: Bool
    var selecting: Bool
    var selected: Bool
    @State private var thumbnail: UIImage?
    /// Half the body cap height: how far above the name's baseline the
    /// middle of its first line sits.
    @ScaledMetric(relativeTo: .body) private var firstLineMiddle: CGFloat = 6

    private var mediaKind: TelegramMediaKind { TelegramMediaKind.infer(row.item.name) }
    private var date: Date? { TelegramText.date(row.item) }

    var body: some View {
        Group {
            if grid {
                VStack(alignment: .leading, spacing: 6) {
                    tile
                        .aspectRatio(1, contentMode: .fit)
                        .overlay(alignment: .bottomTrailing) { if selecting { tileSelectionMark.padding(6) } }
                        .overlay {
                            if selected { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(WharfColor.accent, lineWidth: 3) }
                        }
                    Text(verbatim: row.item.name).font(.footnote).lineLimit(2).truncationMode(.middle).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let date { Text(TelegramText.shortDate(date)).font(.caption2).foregroundStyle(WharfColor.mutedForeground) }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                // At accessibility sizes the mark and tile line up with the
                // name's first line instead of the middle of the wrapped block.
                let lineMiddle = firstLineMiddle
                HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .firstTextBaseline : .center, spacing: 12) {
                    if selecting {
                        WharfSelectionMark(selected: selected)
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + lineMiddle }
                    }
                    tile.frame(width: 32, height: 32)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + lineMiddle }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: row.item.name).font(.body).foregroundStyle(.primary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                        Text(FileText.metadata(for: row.item)).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 76 : 64)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: row.item.name))
        .accessibilityValue(Text([mediaKind.label, date?.formatted(date: .abbreviated, time: .shortened), row.item.hasSize ? FileText.bytes(row.item.size) : nil].compactMap { $0 }.joined(separator: ", ")))
        .task(id: row.id) {
            guard mediaKind.hasThumbnail else { return }
            let image = await model.telegramThumbnail(location: location, directory: directory, item: row.item)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { thumbnail = image }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramSignedOut)) { notification in
            if let id = notification.object as? UUID, model.telegramConnectionID(location) == id { thumbnail = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramImagesCleared)) { _ in thumbnail = nil }
    }

    private var tile: some View {
        GeometryReader { geometry in
            let radius: CGFloat = grid ? 10 : 6
            ZStack {
                if let thumbnail {
                    Color(.secondarySystemBackground)
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                        .clipShape(mediaKind == .videoMessage ? AnyShape(Circle()) : AnyShape(Rectangle()))
                        .transition(.opacity)
                } else {
                    WharfArtworkPlaceholder(systemImage: mediaKind.symbol, side: min(geometry.size.width, geometry.size.height), radius: radius)
                        .overlay(alignment: .bottom) {
                            if grid && mediaKind == .document {
                                Text((row.item.name as NSString).pathExtension.uppercased())
                                    .font(.caption2.weight(.semibold)).foregroundStyle(WharfColor.mutedForeground)
                                    .lineLimit(1).padding(.bottom, 10)
                            }
                        }
                }
                if mediaKind == .animation {
                    // Bottom-leading while selecting: the selection badge takes bottom-trailing.
                    Text("GIF").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                        .padding(.vertical, 4).padding(.horizontal, 6).background(.black.opacity(0.6), in: .capsule)
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: selecting ? .bottomLeading : .bottomTrailing)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
        .accessibilityHidden(true)
    }

    /// Over a thumbnail the white-ringed badge; on a placeholder tile the
    /// plain mark, which stays visible on the light fill.
    @ViewBuilder
    private var tileSelectionMark: some View {
        if thumbnail != nil {
            WharfSelectionBadge(selected: selected)
        } else {
            WharfSelectionMark(selected: selected)
        }
    }
}

extension TelegramRow {
    // The menu and Get Info must agree even if protection was discovered after listing.
    func copyRestricted(downloadProtected: Set<String>) -> Bool {
        protected || downloadProtected.contains(id) || item.audio?.allowsPlaylist == false
    }
}

struct TelegramInfoView: View {
    @Environment(\.dismiss) private var dismiss
    let row: TelegramRow
    let chat: String
    let connectionName: String
    let copyRestricted: Bool

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("Name") { Text(verbatim: row.item.name) }
                LabeledContent("Kind", value: row.kind == .file ? TelegramMediaKind.infer(row.item.name).label : row.kind.label)
                if row.item.hasSize { LabeledContent("Size", value: FileText.bytes(row.item.size)) }
                LabeledContent("Location", value: connectionName)
                if !row.item.isDir { LabeledContent("Chat") { Text(verbatim: chat) } }
                if let date = TelegramText.date(row.item), !row.item.isDir {
                    LabeledContent("Date Sent", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                if row.readOnly { Label("Read Only", systemImage: "lock") }
                if copyRestricted { Text("Telegram doesn't allow this file to be copied from this chat.") }
            }
            .navigationTitle("Get Info")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

struct TelegramProblemPane: View {
    let problem: TelegramProblem
    let retry: () -> Void
    let signIn: () -> Void

    var body: some View {
        WharfEmptyState(problem.title, systemImage: problem.symbol, description: Text(problem.retryMessage)) {
            if problem.kind == .signIn {
                Button("Sign In", action: signIn).buttonStyle(.wharfPrimaryInline)
            } else if problem.kind != .unavailable && problem.kind != .notConfigured {
                TelegramRetryButton(problem: problem, retry: retry).buttonStyle(.wharfPrimaryInline)
            }
        }
    }
}

/// Try Again; during a flood wait it stays disabled and counts down
/// ("Try Again in 0:42", spoken "Try again in 42 seconds"). The caller
/// picks the button style.
struct TelegramRetryButton: View {
    let problem: TelegramProblem
    let retry: () -> Void

    var body: some View {
        if let until = problem.waitUntil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = until.timeIntervalSince(context.date)
                Button(action: retry) { Text(verbatim: Self.title(remaining: remaining)) }
                    .disabled(remaining > 0)
                    .accessibilityLabel(Text(verbatim: Self.spokenTitle(remaining: remaining)))
            }
        } else {
            Button("Try Again", action: retry)
        }
    }

    /// "Try Again in 0:42" while waiting, "Try Again" once it's over.
    static func title(remaining: TimeInterval) -> String {
        guard remaining > 0 else { return String(localized: "Try Again") }
        return String(localized: "Try Again in \(TelegramText.countdown(remaining))")
    }

    /// The VoiceOver label: the wait in words ("Try again in 42 seconds",
    /// "Try again in 1 minute, 5 seconds"), not clock digits.
    static func spokenTitle(remaining: TimeInterval, locale: Locale = .autoupdatingCurrent) -> String {
        guard remaining > 0 else { return String(localized: "Try Again") }
        let seconds = remaining.rounded(.up)
        let words = Duration.seconds(seconds)
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale))
        return String(localized: "Try again in \(words)")
    }
}

extension Notification.Name {
    static let wharfTelegramSignedOut = Notification.Name("WharfTelegramSignedOut")
    static let wharfTelegramSessionChanged = Notification.Name("WharfTelegramSessionChanged")
    static let wharfTelegramImagesCleared = Notification.Name("WharfTelegramImagesCleared")
}
