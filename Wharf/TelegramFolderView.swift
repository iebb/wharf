import SwiftUI
import UniformTypeIdentifiers
import WharfTelegram

/// Telegram's folders are a thin native file browser. Row identity and every
/// operation use the adapter's opaque peer/message route, never a display name.
struct TelegramFolderView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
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
    @State private var next: TelegramCursor?
    @State private var loading = true
    @State private var paging = false
    @State private var problem: TelegramProblem?
    @State private var pageProblem: TelegramProblem?
    @State private var requestID = UUID()
    @State private var query = ""
    @State private var rootByName = false
    /// The root's folder tab (build 5 §2) and the account's folders.
    @State private var tab: TelegramTab = .all
    @State private var folders: [TelegramDialogFilter] = []
    /// Rows already loaded per tab, so switching back shows them at once.
    @State private var tabRows: [TelegramTab: [TelegramRow]] = [:]
    @State private var sortKey: SortKey = .date
    @State private var sortDirection: SortDirection = .descending
    /// Telegram folders' Automatic fallback; folders open in Grid (rev. 1.2.1 §1).
    private let layout = BrowserLayout.grid
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var transferPlan: TransferPlan?
    @State private var downloadListing: (BrowseRoute, TelegramListingRequest)?
    @State private var downloadCheck: Task<Void, Never>?
    @State private var downloadProblem: DownloadProblem?
    @State private var downloadProtected: Set<String> = []
    @State private var info: TelegramRow?
    @State private var showTransfers = false
    @State private var reconnect: Connection?
    @State private var showingImporter = false
    @State private var pickedURLs: [URL] = []
    @State private var confirmSend = false
    @State private var sendProblem: TelegramProblem?
    @State private var sending = false
    @State private var readOnly = false
    @State private var media: FolderMediaState
    @State private var listWidth: CGFloat = 0
    @State private var visible = VisibleChats()
    @State private var viewportHeight: CGFloat = 0

    private var scope: TelegramScope { (try? TelegramScope(path: path)) ?? .root }
    private var title: String { model.telegramTitle(location: location, path: path) }
    private var isChat: Bool { scope.isChat }
    private var isSaved: Bool { model.telegramCachedChat(location, path: path)?.kind == .savedMessages }
    private var grid: Bool { isChat && media.current(fallback: layout) == .grid && !dynamicTypeSize.isAccessibilitySize }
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
    private var rootEmpty: TelegramEmptyRoot? {
        guard scope == .root, query.isEmpty else { return nil }
        return TelegramEmptyRoot.select(folder: selectedFolder?.title, loaded: rows, finished: !loading && next == nil, failed: problem != nil || pageProblem != nil)
    }
    private var displayed: [TelegramRow] {
        if isChat {
            let sorted = FileSort.apply(rows.map(\.item), key: sortKey, direction: sortDirection)
            let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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
    private var selectedRows: [TelegramRow] { displayed.filter { selection.contains($0.id) } }
    private var canCopySelection: Bool { !selectedRows.isEmpty && selectedRows.allSatisfy { !$0.protected && !$0.item.isDir } }
    private var hasCurrentDownloadListing: Bool {
        isChat && !loading && problem == nil && downloadListing?.0 == browseRoute && downloadListing?.1 == listingRequest()
    }
    private var canDownloadSelection: Bool {
        guard hasCurrentDownloadListing, downloadCheck == nil, !selection.isEmpty else { return false }
        let targets = selectedRows
        return Set(targets.map(\.id)) == selection && targets.allSatisfy { downloadMedia(in: $0) != nil }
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
        }
        .background(Color(.systemBackground))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reload() }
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
            media.begin(model: model, location: location, path: path, initial: isChat ? .grid : .list, directory: !isChat)
            await reload()
        }
        .task(id: query) {
            guard isChat else { return }
            do {
                try await Task.sleep(for: .milliseconds(350))
                try Task.checkCancellation()
                await reload()
            } catch { }
        }
        .onChange(of: query) { _, _ in
            // Root search remains a name filter; request more chats while a
            // query is active, so it isn't limited to the first loaded page.
            if !isChat, !query.isEmpty { Task { await loadMore() } }
        }
        .task(id: scope == .root && scenePhase == .active ? browseRoute : nil) {
            // The transport only exposes RPC replies. Poll serially while
            // this root is visible and foregrounded; never scan other tabs.
            guard scope == .root, scenePhase == .active,
                  let session = model.telegramBrowseSession(location) else { return }
            var periodic = false
            while !Task.isCancelled, model.telegramBrowseSession(location) == session {
                await refreshFolders(session: session, periodic: periodic)
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
                periodic = true
            }
        }
        .onChange(of: model.transfers.filter { $0.state == "completed" }.map(\.id)) { Task { await reload() } }
        .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramSignedOut)) { notification in
            if let id = notification.object as? UUID, model.telegramConnectionID(location) == id {
                clear(); problem = .init(kind: .signIn)
            }
        }
        .toolbar {
            // View Options, then Select (folders only), then More.
            if problem == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    if isChat {
                        ViewOptionsButton(state: media, items: items, fallback: layout, listSort: { sortPickers }, ownsSort: false)
                    } else {
                        ViewOptionsButton(state: media, items: [], fallback: .list, listSort: { EmptyView() }, allowedChoices: DirectoryView.choices)
                    }
                }
            }
            if isChat && problem == nil {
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
                if selecting {
                    FileSelectionActions {
                        if isChat && problem == nil {
                            Button {
                                guard canDownloadSelection else { return }
                                beginDownload(selectedRows, selectionIDs: selection)
                            } label: {
                                Label("Download…", systemImage: "arrow.down.to.line").frame(minHeight: 44)
                            }
                            .disabled(!canDownloadSelection)
                        }
                        Button {
                            transferPlan = makePlan(selectedRows)
                        } label: {
                            Text("Copy To…").frame(minHeight: 44)
                        }
                        .disabled(!canCopySelection)
                    } other: {
                        Text("\(selection.count) Selected").font(.footnote).foregroundStyle(.secondary)
                        Button {
                            selection = selection.count == displayed.count ? [] : Set(displayed.filter { !$0.item.isDir }.map(\.id))
                        } label: {
                            Text(selection.count == displayed.count ? "Deselect All" : "Select All").frame(minHeight: 44)
                        }
                    }
                }
                if downloadCheck != nil {
                    ProgressView("Checking Download…").font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .sheet(item: $transferPlan) { plan in DestinationPicker(plan: plan) }
        .onChange(of: transferPlan?.id) { _, id in if id != nil { downloadCheck?.cancel() } }
        .sheet(item: $info) { row in TelegramInfoView(row: row, chat: title, connectionName: model.title(for: location)) }
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .sheet(item: $reconnect, onDismiss: { Task { await reload() } }) { connection in EditConnectionView(connection: connection) }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result, !urls.isEmpty { pickedURLs = urls; confirmSend = true }
        }
        .confirmationDialog(sendTitle, isPresented: $confirmSend, titleVisibility: .visible) {
            Button(pickedURLs.count == 1 ? "Send File" : "Send \(pickedURLs.count) Files") { Task { await sendPickedFiles() } }
            Button("Cancel", role: .cancel) { pickedURLs = [] }
        } message: {
            Text(isSaved ? "This sends the selected files to Saved Messages in your Telegram account." : "This sends the selected files as documents in “\(model.telegramDestinationSummary(location: location, path: path))”. People who can read this chat can access them.")
            if !isSaved { Text("From your Telegram account.") }
        }
        .alert(sendProblem?.title ?? "Couldn't Send", isPresented: Binding(get: { sendProblem != nil }, set: { if !$0 { sendProblem = nil } })) {
            Button("Cancel", role: .cancel) { sendProblem = nil }
        } message: { Text(sendProblem?.message() ?? "") }
        .alert(downloadProblem?.title ?? "", isPresented: Binding(get: { downloadProblem != nil }, set: { if !$0 { downloadProblem = nil } })) {
            Button("OK", role: .cancel) { downloadProblem = nil }
        } message: { Text(downloadProblem?.message ?? "") }
        .onDisappear { downloadCheck?.cancel() }
        .disabled(sending)
    }

    private var list: some View {
        List {
            if let problem {
                TelegramProblemPane(problem: problem, retry: { Task { await reload() } }, signIn: openSignIn)
                    .listRowSeparator(.hidden)
            } else {
                status
                if isChat, let kind = media.mediaKind, !displayed.isEmpty {
                    mediaSections(kind)
                } else if isChat {
                    mediaContent
                } else {
                    if case .topics = scope {
                        Section("Topics") { chatRows }
                    } else {
                        chatRows
                    }
                }
                pageFooter
            }
        }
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
                if let problem {
                    TelegramProblemPane(problem: problem, retry: { Task { await reload() } }, signIn: openSignIn)
                } else {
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
                        .onGeometryChange(for: Bool.self) { geometry in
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
                if let problem {
                    TelegramProblemPane(problem: problem, retry: { Task { await reload() } }, signIn: openSignIn)
                } else {
                    status
                    if case .topics = scope, !displayed.isEmpty {
                        Text("Topics").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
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
                            .onGeometryChange(for: Bool.self) { geometry in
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

    /// Read-only note, loading and empty states, shared by every layout.
    @ViewBuilder
    private var status: some View {
        if readOnly && isChat {
            Label("Read Only · You don't have permission to send files to this chat.", systemImage: "lock")
                .font(.footnote).foregroundStyle(.secondary)
                .listRowSeparator(.hidden)
        }
        if loading && displayed.isEmpty {
            ProgressView(isChat ? "Loading Files…" : "Loading Chats…")
                .frame(maxWidth: .infinity, minHeight: 100)
                .listRowSeparator(.hidden)
        } else if let empty = rootEmpty {
            rootEmptyState(empty).listRowSeparator(.hidden)
        } else if !loading && displayed.isEmpty && next == nil {
            // Saved Messages that didn't resolve gets no invented state;
            // a failed listing already shows its own problem.
            emptyState.listRowSeparator(.hidden)
        }
    }

    @ViewBuilder
    private var pageFooter: some View {
        if let pageProblem {
            VStack(alignment: .leading, spacing: 8) {
                Text("Couldn't Load More").font(.subheadline)
                Text(pageProblem.message()).font(.footnote).foregroundStyle(.secondary)
                TelegramRetryButton(problem: pageProblem) { Task { await loadMore() } }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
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
            .onGeometryChange(for: Bool.self) { geometry in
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
                Section {
                    mediaRows(section.rows)
                } header: {
                    Text(section.title).font(.subheadline.weight(.semibold)).textCase(nil)
                }
            }
        } else {
            mediaRows(displayed)
        }
    }

    @ViewBuilder
    private func mediaRows(_ media: [TelegramRow]) -> some View {
        if grid {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 16)], spacing: 16) {
                ForEach(media) { row in
                    mediaControl(row, grid: true)
                        .task { await prefetchIfNeeded(row) }
                }
            }
            .padding(.vertical, 12)
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            .listRowSeparator(.hidden)
        } else {
            ForEach(media) { row in
                mediaControl(row, grid: false)
                    .task { await prefetchIfNeeded(row) }
            }
        }
    }

    private func mediaControl(_ row: TelegramRow, grid: Bool) -> some View {
        Button {
            if selecting { toggle(row) } else { viewer.open(row.item, location: location, directory: path, siblings: items) }
        } label: {
            TelegramMediaLabel(row: row, location: location, directory: path, grid: grid,
                               selecting: selecting, selected: selection.contains(row.id))
        }
        .buttonStyle(.plain)
        .contextMenu { rowActions(row) }
        .id(row.id)
        .listRowBackground(highlightedName == row.item.name ? Color.accentColor.opacity(0.09) : Color.clear)
        .accessibilityAddTraits(selection.contains(row.id) ? [.isSelected] : [])
        .accessibilityHint(selecting ? Text("Double-tap to toggle selection") : Text("Open"))
    }

    private var options: some View {
        Menu {
            if isChat {
                if !readOnly { Button("Send File from Files…", systemImage: "square.and.arrow.up") { showingImporter = true } }
                if media.mediaKind != .music, items.contains(where: { ViewerRouter.isPlayable($0.name) }) {
                    Button("Play Folder", systemImage: "play.fill") { viewer.playFolder(items, location: location, directory: path) }
                }
            } else {
                Picker("Sort By", selection: $rootByName) {
                    Text("Recent").tag(false)
                    Text("Name").tag(true)
                }
            }
        } label: { Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44) }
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
            actions: { item in if let row = byID[item.path] { rowActions(row) } },
            otherRow: { item in if let row = byID[item.path] { mediaControl(row, grid: false) } },
            options: { ViewOptionsMenu(state: media, items: items, fallback: layout, listSort: { sortPickers }, ownsSort: false) }
        )
    }

    private func rootEmptyState(_ empty: TelegramEmptyRoot) -> some View {
        ContentUnavailableView {
            Label(empty.title, systemImage: empty.symbol)
        } description: {
            Text(empty.message)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(emptyTitle, systemImage: !query.isEmpty ? "magnifyingglass" : (isChat ? "photo.on.rectangle" : "bubble.left.and.bubble.right"))
        } description: {
            if !query.isEmpty {
                Text(scope.isTopic ? "No files in this topic match “\(query)”." : (isChat ? "No files in this chat match “\(query)”." : ""))
            } else if isSaved {
                Text("Copy a file here to send it to Saved Messages.")
            } else if isChat {
                Text("Photos, videos, audio and documents appear here. Text messages and stickers aren't shown.")
            } else if path.isEmpty {
                Text("Your chats will appear here when Telegram returns them.")
            }
        } actions: {
            if isChat && !readOnly && query.isEmpty { Button("Send File from Files…") { showingImporter = true }.buttonStyle(.bordered) }
        }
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
        if pickedURLs.count == 1 { return String(localized: "Send “\(pickedURLs.first?.lastPathComponent ?? "")” to “\(chat)“?") }
        return String(localized: "Send \(pickedURLs.count) Files to “\(chat)“?")
    }

    @ViewBuilder
    private func rowActions(_ row: TelegramRow) -> some View {
        Button("Open") { viewer.open(row.item, location: location, directory: path, siblings: items) }
        if hasCurrentDownloadListing, downloadMedia(in: row) != nil {
            Button("Download…", systemImage: "arrow.down.to.line") { beginDownload([row]) }
                .disabled(downloadCheck != nil)
        }
        Button("Copy To…") { transferPlan = makePlan([row]) }.disabled(row.protected)
        Button("Share") { viewer.share(FileRef(row.item, location: location, directory: path)) }.disabled(row.protected)
        Button("Get Info") { info = row }
        if row.protected { Text("Telegram doesn't allow this file to be copied from this chat.") }
    }

    private func toggle(_ row: TelegramRow) {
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
        return message
    }

    private func beginDownload(_ targets: [TelegramRow], selectionIDs: Set<String>? = nil) {
        guard downloadCheck == nil, transferPlan == nil, let first = targets.first, hasCurrentDownloadListing,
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
                var sourceFileNames: [String: String] = [:]
                for (row, message) in zip(targets, messages) {
                    let item = try await service.item(message)
                    guard stillCurrent() else { return }
                    guard item.id == message else { throw TelegramError.mediaUnavailable }
                    if item.isProtected {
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
                                            sourceFileNames: sourceFileNames, intent: .download)
            } catch {
                guard stillCurrent() else { return }
                let title = targets.count == 1
                    ? String(localized: "Couldn't Download “\(first.item.name)”")
                    : String(localized: "Couldn't Download \(targets.count) Files")
                downloadProblem = DownloadProblem(title: title, message: TelegramProblem.from(error).message())
            }
        }
    }

    private func makePlan(_ targets: [TelegramRow]) -> TransferPlan? {
        guard !targets.isEmpty, targets.allSatisfy({ !$0.protected }) else { return nil }
        var reserved: Set<String> = []
        var names: [String] = []
        var sourcePaths: [String: String] = [:]
        for row in targets {
            let name = reserved.contains(row.item.name) ? NameRules.keepBothName(original: row.item.name, existing: reserved) : row.item.name
            reserved.insert(name); names.append(name); sourcePaths[name] = row.item.path
        }
        return TransferPlan(action: "copy", name: names[0], source: location, sourceDirectory: path,
                            additionalNames: Array(names.dropFirst()), sourcePaths: sourcePaths)
    }

    private func openSignIn() {
        guard let id = model.telegramConnectionID(location), let connection = model.connections.first(where: { $0.id == id }) else { return }
        reconnect = connection
    }

    /// A tab tap: remembered per account; rows already loaded show at once.
    private func choose(_ value: TelegramTab) {
        guard value != tab, let session = model.telegramBrowseSession(location) else { return }
        if let key = tabKey { UserDefaults.standard.set(value.storage, forKey: key) }
        showTab(value)
        let token = requestID
        Task {
            guard requestID == token, model.telegramBrowseSession(location) == session else { return }
            await reload()
        }
    }

    private func showTab(_ value: TelegramTab) {
        if tab != value { visible.reset() }
        tab = value
        requestID = UUID()
        selection = []
        loading = true; paging = false; problem = nil; pageProblem = nil
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
            rows = tabRows[value] ?? []
            next = nil
        }
    }

    /// A missing or unavailable folder falls back to All Chats. A transient
    /// failure hides the tabs without discarding the remembered selection.
    private func refreshFolders(session: TelegramBrowseSession, periodic: Bool) async {
        guard let refresh = await model.refreshTelegramFolders(location), !Task.isCancelled,
              model.telegramBrowseSession(location) == session else { return }
        let previous = selectedFolder
        let fresh = refresh.folders
        if folders != fresh {
            // Reusing a folder ID isn't enough: its membership rules may
            // have changed, or the folder could have disappeared.
            for folder in folders where !fresh.contains(folder) { tabRows[.folder(folder.id)] = nil }
            folders = fresh
        }
        let stored = tabKey.flatMap { UserDefaults.standard.string(forKey: $0) }
        let resolved = TelegramFolderTabs.resolve(stored: stored, folders: fresh)
        if case .loaded = refresh, resolved == .all, case .folder = TelegramTab(storage: stored), let key = tabKey {
            UserDefaults.standard.removeObject(forKey: key)
        }
        if resolved != tab {
            showTab(resolved)
            await reload()
        } else if let folder = selectedFolder,
                  refresh.shouldReload(folder, previous: previous, periodic: periodic) {
            if folder != previous { showTab(resolved) }
            if folder != previous || !loading { await reload(keepingRowsOnFailure: folder == previous) }
        }
    }

    private func clear() {
        downloadCheck?.cancel()
        downloadListing = nil; downloadProtected = []; downloadProblem = nil
        rows = []; next = nil; problem = nil; pageProblem = nil; selection = []; loading = false; paging = false
        tabRows = [:]; folders = []; tab = .all; readOnly = false
        requestID = UUID()
    }

    private func listingRequest() -> TelegramListingRequest {
        TelegramListingRequest(id: requestID, tab: tab, scope: scope, query: query)
    }

    private func reload(keepingRowsOnFailure: Bool = false) async {
        guard let session = model.telegramBrowseSession(location) else { return }
        requestID = UUID()
        let request = listingRequest()
        let folder = scope == .root ? selectedFolder : nil
        loading = true; paging = false; problem = nil; pageProblem = nil; next = nil
        defer { if requestID == request.id { loading = false } }
        do {
            let page = if let folder {
                try await model.telegramFolderPage(location: location, folder: folder)
            } else {
                try await model.telegramPage(location: location, path: path, query: request.serverQuery ?? "", cursor: nil)
            }
            try Task.checkCancellation()
            guard listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            if rows != page.rows { rows = page.rows }
            downloadListing = (browseRoute, request)
            next = page.next
            if scope == .root, tabRows[request.tab] != page.rows { tabRows[request.tab] = page.rows }
            if request.serverQuery == "" { model.recordTelegramFiles(location, path: path, files: rows.map(\.item), complete: next == nil) }
            if isChat { await media.listed(rows.map(\.item), fallback: layout) }
            guard listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            readOnly = model.telegramCanSendMedia(location, path: path) == false
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            let mapped = TelegramProblem.from(error)
            if mapped.kind == .signIn { clear(); problem = mapped }
            else if !keepingRowsOnFailure { rows = []; next = nil; problem = mapped }
            if isChat { model.forgetTelegramFiles(location, path: path) }
        }
    }

    private func loadMore() async {
        guard let cursor = next, !paging, !loading, let session = model.telegramBrowseSession(location) else { return }
        let request = listingRequest()
        paging = true; pageProblem = nil
        defer { if requestID == request.id { paging = false } }
        do {
            let page = try await model.telegramPage(location: location, path: path, query: request.serverQuery ?? "", cursor: cursor)
            try Task.checkCancellation()
            guard listingRequest() == request, model.telegramBrowseSession(location) == session else { return }
            var existing = Set(rows.map(\.id))
            rows.append(contentsOf: page.rows.filter { existing.insert($0.id).inserted })
            next = page.next
            if scope == .root { tabRows[request.tab] = rows }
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
        guard next != nil, pageProblem == nil, let index = displayed.firstIndex(where: { $0.id == row.id }),
              displayed.count - index <= (grid || directoryGrid ? 42 : 24) else { return }
        await loadMore()
    }

    private func sendPickedFiles() async {
        guard !pickedURLs.isEmpty else { return }
        sending = true
        defer { sending = false; pickedURLs = [] }
        do {
            try await model.sendToTelegram(pickedURLs, location: location, path: path)
            showTransfers = true
        } catch { sendProblem = TelegramProblem.from(error) }
    }
}

private struct RootDirectoryClip: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled { content.clipped() } else { content }
    }
}

/// Local directory filters never change the underlying request. In-chat
/// media searches do, so their late results must still be rejected.
struct TelegramListingRequest: Equatable {
    let id: UUID
    let tab: TelegramTab
    let serverQuery: String?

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
    @Environment(\.colorScheme) private var colorScheme
    let row: TelegramRow
    let location: LocationRef
    let directory: String
    var grid: Bool
    var selecting: Bool
    var selected: Bool
    @State private var thumbnail: UIImage?

    private var mediaKind: TelegramMediaKind { TelegramMediaKind.infer(row.item.name) }
    private var date: Date? { TelegramText.date(row.item) }

    var body: some View {
        Group {
            if grid {
                VStack(alignment: .leading, spacing: 6) {
                    tile
                        .aspectRatio(1, contentMode: .fit)
                        .overlay(alignment: .topTrailing) { if selecting { selectionMark.padding(2) } }
                        .overlay {
                            if selected { RoundedRectangle(cornerRadius: 10).strokeBorder(colorScheme == .dark ? Color(red: 100 / 255, green: 169 / 255, blue: 1) : WharfColor.primaryAction, lineWidth: 3) }
                        }
                    Text(verbatim: row.item.name).font(.footnote).lineLimit(2).truncationMode(.middle).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let date { Text(TelegramText.shortDate(date)).font(.system(size: 11)).foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                HStack(spacing: 12) {
                    if selecting { selectionMark }
                    tile.frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: row.item.name).font(.body).foregroundStyle(.primary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                        Text(FileText.metadata(for: row.item)).font(.footnote).foregroundStyle(.secondary)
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
            ZStack {
                Color(.secondarySystemBackground)
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                        .clipShape(mediaKind == .videoMessage ? AnyShape(Circle()) : AnyShape(Rectangle()))
                        .transition(.opacity)
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: mediaKind.symbol).font(.system(size: grid ? 34 : 24))
                        if grid && mediaKind == .document {
                            Text((row.item.name as NSString).pathExtension.uppercased()).font(.system(size: 11, weight: .semibold))
                        }
                    }.foregroundStyle(.secondary)
                }
                if mediaKind == .animation {
                    VStack { Spacer(); HStack { Spacer(); Text("GIF").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                        .padding(.vertical, 4).padding(.horizontal, 6).background(.black.opacity(0.6), in: .capsule) }.padding(6) }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: grid ? 10 : 6, style: .continuous))
        }
        .accessibilityHidden(true)
    }

    private var selectionMark: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 24)).foregroundStyle(selected ? Color.accentColor : Color.white)
            .shadow(color: .black.opacity(0.35), radius: 1)
            .frame(width: 44, height: 44).accessibilityHidden(true)
    }
}

struct TelegramInfoView: View {
    @Environment(\.dismiss) private var dismiss
    let row: TelegramRow
    let chat: String
    let connectionName: String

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
                if row.protected { Text("Telegram doesn't allow this file to be copied from this chat.") }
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
        ContentUnavailableView {
            Label(problem.title, systemImage: problem.symbol)
        } description: {
            Text(problem.message())
        } actions: {
            if problem.kind == .signIn {
                Button("Sign In", action: signIn).buttonStyle(.borderedProminent).tint(WharfColor.primaryAction)
            } else if problem.kind != .unavailable && problem.kind != .notConfigured {
                TelegramRetryButton(problem: problem, retry: retry)
            }
        }
    }
}

struct TelegramRetryButton: View {
    let problem: TelegramProblem
    let retry: () -> Void

    var body: some View {
        if let until = problem.waitUntil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Button("Try Again", action: retry).disabled(context.date < until)
            }
        } else {
            Button("Try Again", action: retry)
        }
    }
}

extension Notification.Name {
    static let wharfTelegramSignedOut = Notification.Name("WharfTelegramSignedOut")
    static let wharfTelegramImagesCleared = Notification.Name("WharfTelegramImagesCleared")
}
