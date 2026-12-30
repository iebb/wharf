import SwiftUI
import UIKit

struct MusicHomeView: View {
    @Binding var playerReturn: UUID?
    @Binding var query: String
    @Binding var browsing: Bool
    @Binding var showTransfers: Bool
    @Binding var clearing: Bool
    let openingHistory: Bool
    let play: ([MediaHistoryEntry]) -> Void

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .callout) private var minimumTitle: CGFloat = 94
    @ScaledMetric(relativeTo: .subheadline) private var minimumPair: CGFloat = 305
    @AppStorage(MusicHomeLayout.key) private var savedLayout = MusicHomeLayout.trackList.rawValue
    @State private var atTop = true
    @State private var visibleSongs: [UUID] = []
    @State private var layoutAnchor: UUID?
    @State private var searching = false
    @FocusState private var editing: Bool
    @AccessibilityFocusState(for: .voiceOver) private var focused: UUID?
    @AccessibilityFocusState(for: .voiceOver) private var focusedOptions: UUID?
    @AccessibilityFocusState(for: .voiceOver) private var playlistFocus: Bool
    @State private var playlistLibrary = PlaylistLibraryPresentation()
    @State private var playlistRequest: PlaylistTrackRequest?
    @State private var playlistReturn: UUID?
    @State private var openingCache: CachedMusicRequest?
    @State private var removing: CachedMusicRequest?
    @State private var removalReturn: CachedMusicReturnAnchor?

    private var layout: MusicHomeLayout { MusicHomeLayout(saved: savedLayout) }
    private var busy: Bool { openingHistory || openingCache != nil || playlistLibrary.startingPlayback }

    var body: some View {
        let content = MusicHomeContent(model: model, query: query)
        GeometryReader { bounds in
            page(content, size: bounds.size)
                .toolbar { options(content, width: bounds.size.width) }
        }
        .frame(maxWidth: 730)
        .frame(maxWidth: .infinity)
        .background { MusicHomeBackground(layout: layout, firstVisit: content.scope == .empty) }
        .safeAreaInset(edge: .top, spacing: 0) {
            if content.hasHistory && (searching || !query.isEmpty) { searchField }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { MusicHomePlayer() }
        .modifier(PlaylistLibraryPresenter(presentation: $playlistLibrary, focused: $playlistFocus))
        .onChange(of: playlistRequest?.id) { _, id in
            if id != nil { playlistReturn = playlistRequest?.track?.id }
        }
        .playlistTrackSheet($playlistRequest, onDismiss: {
            focusedOptions = playlistReturn
            playlistReturn = nil
        })
        .onChange(of: content.scope) { _, scope in
            if scope != .loading && !content.hasHistory { endSearch() }
        }
        .onChange(of: phase) { _, phase in
            if phase != .active { removing = nil; removalReturn = nil }
        }
    }

    private func page(_ content: MusicHomeContent, size: CGSize) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    if content.scope == .empty && layout == .recordShelf {
                        MusicHomeWelcome(layout: layout, height: size.height) { browsing = true }
                    }
                    if content.scope != .loading {
                        shortcuts(firstVisit: content.scope == .empty, size: size)
                        failures(content)
                    }
                    switch content.scope {
                    case .empty:
                        if layout == .trackList {
                            MusicHomeWelcome(layout: layout, height: size.height) { browsing = true }
                        }
                    case .history, .cache:
                        tracks(content, width: size.width)
                    case .playlists:
                        playlistRows(content.playlists)
                    case .noResults:
                        ContentUnavailableView {
                            Label("No Results", systemImage: "magnifyingglass")
                        } actions: {
                            Button("Clear Search", action: endSearch).buttonStyle(.wharfPrimaryInline)
                        }
                        .padding(.top, 32)
                    case .loading, .unavailable: EmptyView()
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 14)
            }
            .scrollDismissesKeyboard(.immediately)
            .disabled(busy)
            .overlay {
                if content.scope == .loading { ProgressView().accessibilityLabel("Loading Music") }
                else if busy { ProgressView().accessibilityLabel("Opening Track") }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top <= 1
            } action: { _, top in atTop = top }
            .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.25) { visibleSongs = $0 }
            .onChange(of: savedLayout) { _, _ in
                // The scroll container, sheets and playback owner never change
                // identity. Re-pin only a song that was already on screen.
                defer { layoutAnchor = nil }
                guard let layoutAnchor, content.songs.contains(where: { $0.id == layoutAnchor }) else { return }
                proxy.scrollTo(layoutAnchor, anchor: .top)
            }
            .onChange(of: query) { _, _ in
                if content.hasHistory, let first = content.songs.first { proxy.scrollTo(first.id) }
            }
            .sheet(item: $removing, onDismiss: { afterRemoval(using: proxy) }) { request in
                CachedMusicRemoval(request: request, selection: $removing, fromMusicHome: true)
            }
            .task(id: viewer.surface == nil && content.scope != .loading) {
                guard viewer.surface == nil, content.scope != .loading, let id = playerReturn else { return }
                let target = content.songs.contains(where: { $0.id == id }) || id == CachedMusicSection.anchor
                    ? id : content.songs.first?.id ?? CachedMusicSection.anchor
                await Task.yield()
                guard !Task.isCancelled, playerReturn == id else { return }
                proxy.scrollTo(target, anchor: .center)
                await Task.yield()
                if !Task.isCancelled, playerReturn == id { focused = target; playerReturn = nil }
            }
        }
    }

    private func shortcuts(firstVisit: Bool, size: CGSize) -> some View {
        let style: MusicHomeShortcut.Style = !firstVisit ? .compact : layout == .trackList ? .row : .card
        let inset: CGFloat = style == .card ? 26 : 20
        let gap: CGFloat = style == .row ? 0 : style == .card ? 12 : 11
        let stacked = style == .row || type.isAccessibilitySize || size.width - 2 * inset < minimumPair
        let stack = stacked ? AnyLayout(VStackLayout(spacing: gap)) : AnyLayout(HStackLayout(spacing: gap))
        return stack {
            LocalPlaylistSection(style: style, presentation: $playlistLibrary, focused: $playlistFocus)
            if PlayedMusicPolicy.manualAvailable {
                CachedMusicSection(style: style, focus: $focused, playerReturn: $playerReturn, opening: $openingCache)
                    .id(CachedMusicSection.anchor)
            }
        }
        .padding(.horizontal, inset)
        .padding(.top, style == .row ? 24 : style == .compact ? 18 : size.height < 555 ? 20 : 54)
    }

    @ViewBuilder private func failures(_ content: MusicHomeContent) -> some View {
        if content.playlistsFailed {
            failure("Couldn’t Load Playlists") { model.localPlaylists.retry() }
        }
        if content.cacheFailed {
            failure("Couldn’t Load Cached Music") { model.reconcileCachedMusic() }
        }
    }

    private func failure(_ title: LocalizedStringKey, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Text(title).font(.headline).multilineTextAlignment(.center)
            Button(action: retry) { Text("Try Again").frame(minWidth: 44, minHeight: 44) }
                .accessibilityValue(Text(title))
        }
        .padding(.top, 18).padding(.horizontal, 20)
    }

    private func tracks(_ content: MusicHomeContent, width: CGFloat) -> some View {
        let single = content.songs.count == 1
        let shelf = layout.usesShelf(width: width, single: single, accessibility: type.isAccessibilitySize,
                                     minimumTitle: minimumTitle)
        let columns = shelf && !single ? 2 : 1
        let rowWidth = max(0, width - 40)
        let side = shelf ? (single ? min(246, rowWidth) : (rowWidth - 15) / 2) : rowWidth
        let heading: LocalizedStringKey = content.scope == .cache ? "Ready to Play Offline"
            : content.hasSinglePlay ? "Last Played" : "Recently Played"
        return VStack(spacing: 10) {
            MusicHomeHeader(title: heading, batch: content.batch, play: play)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 15, alignment: .top), count: columns),
                      spacing: shelf ? 19 : 0) {
                ForEach(content.songs) { song in
                    MusicHomeTrack(song: song, shelf: shelf, single: single, width: side, focus: $focused,
                                   optionsFocus: $focusedOptions, playlistRequest: $playlistRequest,
                                   play: { open(song) }, remove: { remove(song, in: content) })
                        .frame(width: side)
                        .overlay(alignment: .bottom) {
                            if !shelf && song.id != content.songs.last?.id {
                                MusicHomeRule().padding(.leading, type.isAccessibilitySize ? 0 : 64)
                            }
                        }
                        .id(song.id)
                }
            }
            .scrollTargetLayout()
        }
        .padding(.top, 14).padding(.horizontal, 20)
    }

    private func playlistRows(_ lists: [LocalPlaylist]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(lists) { list in
                Button {
                    guard playlistLibrary.session == nil, !busy else { return }
                    playlistLibrary.session = .init(initialPlaylist: list.id)
                } label: {
                    HStack(spacing: 8) {
                        PlaylistLabel(playlist: list)
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                            .foregroundStyle(MusicHomeColor.detail).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("music-playlist-\(list.id.uuidString)")
                .overlay(alignment: .bottom) {
                    if list.id != lists.last?.id { MusicHomeRule().padding(.leading, 56) }
                }
            }
        }
        .padding(.horizontal, 20).padding(.top, 14)
    }

    private func open(_ song: MusicHomeSong) {
        guard phase == .active, !busy else { return }
        if let entry = song.history { play([entry]) }
        else { openingCache = CachedMusicRequest(track: song.id) }
    }

    private func remove(_ song: MusicHomeSong, in content: MusicHomeContent) {
        guard phase == .active, !busy else { return }
        if let entry = song.history { model.mediaHistory.remove(entry.id) }
        else if removing == nil, MusicHomeContent.cachedEntries(in: model).contains(where: { $0.id == song.id }) {
            removalReturn = CachedMusicReturnAnchor(target: song.id, in: content.songs.map(\.id))
            removing = CachedMusicRequest(track: song.id)
        }
    }

    private func afterRemoval(using proxy: ScrollViewProxy) {
        defer { removalReturn = nil }
        guard phase == .active, UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning else { return }
        let id = removalReturn?.resolve(in: MusicHomeContent.cachedEntries(in: model).map(\.id)) ?? CachedMusicSection.anchor
        proxy.scrollTo(id)
        Task { @MainActor in
            await Task.yield()
            if phase == .active { focused = id }
        }
    }
}

private extension MusicHomeView {
    @ToolbarContentBuilder func options(_ content: MusicHomeContent, width: CGFloat) -> some ToolbarContent {
        let count = model.activeTransferCount
        // Only promote jobs this sheet actually displays. A playlist writer
        // reports its own progress alongside the song instead.
        let transfers = count > 0 || model.offlineCacheJob?.state == .failed ||
            model.visibleTransfers.contains { $0.state == "failed" && $0.retryRestriction != .superseded }
        let compact = type.isAccessibilitySize || width < (transfers ? 395 : 345)
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Section("View") {
                    Picker("View", selection: selection(content)) {
                        ForEach(MusicHomeLayout.allCases, id: \.self) { style in
                            Label(style.label, systemImage: style.symbol).tag(style)
                        }
                    }
                    .pickerStyle(.inline)
                }
                if !transfers || content.hasHistory {
                    Section {
                        if compact && content.hasHistory { searchAction }
                        if !transfers { transferAction(count: count) }
                        if content.hasHistory {
                            Button("Clear History", systemImage: "trash", role: .destructive) {
                                editing = false
                                clearing = true
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
            }
            .menuOrder(.fixed)
            .accessibilityLabel("Music Options")
            .accessibilityValue(Text(layout.label))
            .accessibilityIdentifier("music-options")
            if transfers { transferAction(count: count) }
            if content.hasHistory && !compact { searchAction }
            if content.scope != .empty && content.scope != .loading {
                Button { editing = false; browsing = true } label: {
                    Label("Browse Folders", systemImage: "folder").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityHint(Text(MediaLibrary.music.browseHint))
                .accessibilityIdentifier("music-browse")
            }
        }
    }

    func selection(_ content: MusicHomeContent) -> Binding<MusicHomeLayout> {
        Binding(get: { layout }, set: { next in
            guard next != layout else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = reduceMotion
            withTransaction(transaction) {
                layoutAnchor = content.anchor(visible: visibleSongs, atTop: atTop)
                savedLayout = next.rawValue
            }
        })
    }

    func transferAction(count: Int) -> some View {
        Button { editing = false; showTransfers = true } label: {
            Label("Transfers", systemImage: "arrow.left.arrow.right").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(count > 0 ? Text("Transfers, \(count) active") : Text("Transfers"))
        .accessibilityIdentifier("music-transfers")
    }

    var searchAction: some View {
        Button { searching = true; editing = true } label: {
            Label("Search Music History", systemImage: "magnifyingglass").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier("music-search")
    }

    var searchField: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField("Search Music History", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search).focused($editing)
                    .accessibilityIdentifier("music-history-search")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.leading, 12).padding(.trailing, query.isEmpty ? 12 : 0)
            .frame(minHeight: 44)
            .background(MusicHomeColor.fill, in: Capsule())
            Button("Cancel", action: endSearch).frame(minWidth: 44, minHeight: 44)
        }
        .padding(.horizontal, 20).padding(.vertical, 6)
        .background(MusicHomeColor.background)
        .onAppear { if searching { editing = true } }
    }

    func endSearch() {
        editing = false
        searching = false
        query = ""
    }
}
