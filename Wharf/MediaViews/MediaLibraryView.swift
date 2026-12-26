import Combine
import SwiftUI

/// Unlike a folder presentation this has no Photos case, and unlike a
/// LocationRef it can't become a copy/move/download destination.
enum MediaLibrary: String, CaseIterable {
    case music, videos

    var kind: MediaKind { self == .music ? .music : .videos }
    var title: String { self == .music ? String(localized: "Music") : String(localized: "Videos") }
    var symbol: String { self == .music ? "music.note" : "film.fill" }
    var options: LocalizedStringKey { self == .music ? "Music Options" : "Video Options" }
    var openTitle: LocalizedStringKey { self == .music ? "Open in Music" : "Open in Videos" }
    var browseHint: LocalizedStringKey {
        self == .music ? "Choose a folder to open in Music view." : "Choose a folder to open in Videos view."
    }
    var clearTitle: LocalizedStringKey { self == .music ? "Clear Music History" : "Clear Video History" }

    static func matching(_ query: String, hidden: Bool) -> [MediaLibrary] {
        guard !hidden else { return [] }
        return allCases.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
    }
}

struct MediaLibraryView: View {
    let library: MediaLibrary
    @Binding var playerReturn: UUID?
    @Binding var query: String
    let openFolder: (FolderRoute) -> Void

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var type
    @AccessibilityFocusState(for: .voiceOver) private var focused: UUID?
    @AccessibilityFocusState(for: .voiceOver) private var focusedOptions: UUID?
    @State private var playlistRequest: PlaylistTrackRequest?
    @State private var playlistLibrary = PlaylistLibraryPresentation()
    @AccessibilityFocusState(for: .voiceOver) private var playlistFocus: Bool
    @State private var playlistReturn: UUID?
    @State private var browsing = false
    @State private var chosenFolder: FolderRoute?
    @State private var showTransfers = false
    @State private var clearing = false
    @State private var observedPlayerActive: Bool?
    @State private var opening: Task<Void, Never>?
    @State private var issue: OpenIssue?
    @State private var leadPreview: MediaLibraryArtwork.Preview?
    @State private var playlistRowHeight: CGFloat = 55
    @State private var cacheRowHeight: CGFloat = 55 // CachedMusicSection's minimum until measured.

    private enum OpenIssue { case changed, unavailable }

    // Seed the first frame from the actual player. Observe only activation
    // changes; elapsed-time ticks belong to the shared mini player.
    private var playerActive: Bool { observedPlayerActive ?? viewer.playback.isActive }

    var body: some View {
        let sections = MediaLibrarySections(library: library, entries: model.mediaHistory.entries,
                                            query: query, playerActive: playerActive)
        let hasHistory = !sections.history.isEmpty
        let cacheAvailable = library == .music && PlayedMusicPolicy.manualAvailable
        let hasCopies = cacheAvailable && !hasHistory && !model.cachedMusicEntries.isEmpty
        let hasPlayer = library == .music && playerActive
        let restoring = sections.isEmpty && model.mediaHistory.isRestoring
        let empty = sections.showsEmptyState(restoring: restoring, searching: !query.isEmpty,
                                            playerActive: hasPlayer, hasCopies: hasCopies)
        // Resolve just the lead's existing local frame before laying out Videos.
        // A late thumbnail must not move all the other rows and their focus.
        let lead = sections.continuing.first
        let preparing = lead != nil && leadPreview?.id != lead?.id
        GeometryReader { pane in
            let layout = MediaLibraryLayout(size: pane.size)
            historyList(sections, layout: layout, cacheAvailable: cacheAvailable,
                        empty: empty, loading: restoring || preparing)
        }
        .frame(maxWidth: 730)
        .frame(maxWidth: .infinity)
        .task(id: lead?.id) {
            guard let lead else { leadPreview = nil; return }
            guard leadPreview?.id != lead.id else { return }
            let preview = await MediaLibraryArtwork.preview(for: lead, featured: true)
            if !Task.isCancelled { leadPreview = preview }
        }
        .navigationTitle(library.title)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            options(showBrowse: hasHistory || cacheAvailable || (library == .music && !query.isEmpty),
                    hasEntries: hasHistory)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BrowserDock(query: $query,
                        prompt: library == .music ? String(localized: "Search Music History") : String(localized: "Search Video History"),
                        showTransfers: $showTransfers, showsSearch: hasHistory || !query.isEmpty)
        }
        .onReceive(viewer.playback.$phase.map { $0 != .idle }.removeDuplicates()) { active in
            if observedPlayerActive != active { observedPlayerActive = active }
        }
        .onDisappear { opening?.cancel(); opening = nil }
        .sheet(isPresented: $browsing, onDismiss: {
            guard let chosenFolder else { return }
            self.chosenFolder = nil
            openFolder(chosenFolder)
        }) {
            MediaLibraryFolderBrowser(library: library) { chosenFolder = $0 }
        }
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .modifier(PlaylistLibraryPresenter(presentation: $playlistLibrary, focused: $playlistFocus))
        .onChange(of: playlistRequest?.id) { _, id in
            if id != nil { playlistReturn = playlistRequest?.track?.id }
        }
        .playlistTrackSheet($playlistRequest, onDismiss: {
            focusedOptions = playlistReturn
            playlistReturn = nil
        })
        .alert(library == .music ? Text("Clear Music History?") : Text("Clear Video History?"), isPresented: $clearing) {
            Button(library.clearTitle, role: .destructive) {
                model.mediaHistory.clear(library.kind)
                query = ""
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            if library == .music {
                Text("This clears your listening history on this device. Your files and cached music stay where they are.")
            } else {
                Text("This clears your viewing history and forgets where you stopped. Your files stay where they are.")
            }
        }
        .alert(errorTitle, isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } }), presenting: issue) { _ in
            Button("Browse Folders") { browsing = true }
            Button("Cancel", role: .cancel) { }
        } message: { problem in
            if problem == .changed {
                if library == .music { Text("Open the current version from its folder.") }
                else { Text("Open the current version from its folder to start at the beginning.") }
            } else {
                Text("Check the original folder and try again.")
            }
        }
        .privacySensitive()
    }

    @ToolbarContentBuilder
    private func options(showBrowse: Bool, hasEntries: Bool) -> some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if showBrowse {
                Button { browsing = true } label: {
                    Label("Browse Folders", systemImage: "folder").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityHint(Text(library.browseHint))
            }
            if hasEntries {
                Menu {
                    Button(library.clearTitle, systemImage: "clock.arrow.circlepath", role: .destructive) { clearing = true }
                } label: {
                    Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(Text(library.options))
            }
        }
    }

    private func historyList(_ sections: MediaLibrarySections, layout: MediaLibraryLayout,
                             cacheAvailable: Bool, empty: Bool, loading: Bool) -> some View {
        ScrollViewReader { proxy in
            List {
                if let entry = sections.lastPlayed {
                    row(entry, featured: true, sections: sections, layout: layout)
                }
                if library == .music {
                    LocalPlaylistSection(presentation: $playlistLibrary, focused: $playlistFocus)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { playlistRowHeight = $0 }
                }
                // The sheet presenter must outlive removal of the last copy,
                // a history clear, and changes to the history search.
                if cacheAvailable {
                    CachedMusicSection(focus: $focused, playerReturn: $playerReturn)
                        .id(CachedMusicSection.anchor)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cacheRowHeight = $0 }
                }
                if !loading {
                    if !sections.continuing.isEmpty {
                        heading("Continue Watching", layout: layout)
                        ForEach(sections.continuing) { entry in
                            row(entry, featured: entry.id == sections.continuing.first?.id,
                                sections: sections, layout: layout)
                        }
                    }
                    if !sections.recent.isEmpty {
                        heading("Recently Played", layout: layout)
                        if let batch = sections.batch {
                            MediaLibraryPlayButtons(width: layout.contentWidth,
                                                    playAll: { play(batch) }, shuffle: { play(batch.shuffled()) })
                                .listRowInsets(EdgeInsets(top: 0, leading: layout.inset, bottom: 6, trailing: layout.inset))
                                .listRowSeparator(.hidden)
                        }
                        ForEach(sections.recent) { entry in
                            row(entry, featured: false, sections: sections, layout: layout)
                        }
                    }
                    if library == .music && empty {
                        // Keep Music’s shortcuts visible above the scrollable empty state.
                        let shortcuts = playlistRowHeight + (cacheAvailable ? cacheRowHeight : 0)
                        let center = layout.wide && query.isEmpty && !type.isAccessibilitySize
                        emptyContent.fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 24)
                            .frame(minHeight: center ? max(0, layout.size.height - 2 * shortcuts) : nil)
                            .listRowInsets(center ? EdgeInsets() : nil)
                            .listRowSeparator(.hidden)
                    } else if library == .music && playerActive && !cacheAvailable && sections.history.isEmpty && query.isEmpty {
                        browseRow
                    }
                }
            }
            .listStyle(.plain)
            .disabled(opening != nil)
            .scrollDismissesKeyboard(.immediately)
            .wharfEmptyState(when: empty && library == .videos, listIsEmpty: true) {
                if type.isAccessibilitySize {
                    ScrollView { emptyContent }.scrollBounceBehavior(.basedOnSize)
                } else {
                    emptyContent
                }
            }
            .overlay {
                if loading || opening != nil { MediaLibraryActivity() }
            }
            .task(id: viewer.surface == nil && !loading) {
                // On iPad the player can replace the entire detail column.
                // Restore focus only after the correct row is back in the List.
                guard viewer.surface == nil, !loading, let id = playerReturn else { return }
                let target: UUID
                if cacheAvailable && id == CachedMusicSection.anchor {
                    target = id
                } else {
                    let visible = [sections.lastPlayed].compactMap { $0 } + sections.continuing + sections.recent
                    guard let row = visible.first(where: { $0.id == id }) ?? visible.first else {
                        playerReturn = nil
                        return
                    }
                    target = row.id
                }
                await Task.yield()
                guard !Task.isCancelled, playerReturn == id else { return }
                proxy.scrollTo(target, anchor: .center)
                await Task.yield()
                if !Task.isCancelled, playerReturn == id { focused = target; playerReturn = nil }
            }
        }
    }

    private func heading(_ title: LocalizedStringKey, layout: MediaLibraryLayout) -> some View {
        Text(title)
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
            .listRowInsets(EdgeInsets(top: 24, leading: layout.inset, bottom: 12, trailing: layout.inset))
            .listRowSeparator(.hidden)
    }

    private var errorTitle: Text {
        guard issue == .changed else { return Text("Can’t Open This File") }
        return library == .music ? Text("Track Has Changed") : Text("Video Has Changed")
    }

    // This can also be a List row beneath the Music shortcuts. Only the standalone
    // overlay needs its own scrolling container at accessibility sizes.
    private var emptyContent: some View {
        ContentUnavailableView {
            if !query.isEmpty { Label("No Results", systemImage: "magnifyingglass") }
            else if library == .music { Label("No Recent Music", systemImage: library.symbol) }
            else { Label("No Recent Videos", systemImage: library.symbol) }
        } description: {
            if query.isEmpty {
                (library == .music ? Text("Open a folder to play a track.") : Text("Open a folder to play a video."))
                    .foregroundStyle(WharfColor.mutedForeground)
            }
        } actions: {
            if !query.isEmpty {
                Button("Clear Search") { query = "" }.buttonStyle(.wharfPrimaryInline)
            } else {
                Button("Browse Folders") { browsing = true }
                    .buttonStyle(WharfPrimaryButtonStyle(width: .intrinsic, minHeight: 46))
                    .accessibilityHint(Text(library.browseHint))
            }
        }
    }

    private var browseRow: some View {
        Button { browsing = true } label: {
            Label("Browse Folders", systemImage: "folder").frame(minHeight: 44)
        }
        .accessibilityHint(Text(library.browseHint))
    }

    private func row(_ entry: MediaHistoryEntry, featured: Bool, sections: MediaLibrarySections,
                     layout: MediaLibraryLayout) -> some View {
        MediaLibraryRow(library: library, entry: entry, source: sections.source(for: entry, device: model.deviceName),
                        featured: featured, layout: layout, leadPreview: featured ? leadPreview : nil, focus: $focused,
                        optionsFocus: $focusedOptions, playlistRequest: $playlistRequest,
                        play: { startOver in play([entry], startOver: startOver) },
                        remove: { model.mediaHistory.remove(entry.id) })
            .id(entry.id)
    }

    private func play(_ entries: [MediaHistoryEntry], startOver: Bool = false) {
        guard opening == nil, let first = entries.first else { return }
        // Only explicit Play All/Shuffle can build a queue. A video always
        // opens by itself, including when choosing Start Over from its menu.
        guard entries.count == 1 || (library == .music && MediaLibrarySections.canQueue(entries)) else { return }
        opening = Task {
            defer { opening = nil }
            do {
                try Task.checkCancellation()
                playerReturn = first.id
                try await viewer.openHistory(entries, at: 0, startOver: startOver)
            } catch {
                guard !Task.isCancelled else { return }
                playerReturn = nil
                if error is CancellationError { return }
                if let failure = error as? MediaHistoryError {
                    issue = failure == .changed ? .changed : .unavailable
                } else if let failure = error as? EngineFailure {
                    issue = failure.code == "changed" ? .changed : .unavailable
                } else {
                    issue = .unavailable
                }
            }
        }
    }
}

private struct MediaLibraryActivity: View {
    @State private var visible = false

    var body: some View {
        ProgressView()
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(!visible)
            .allowsHitTesting(false)
            .task {
                try? await Task.sleep(for: .milliseconds(200))
                if !Task.isCancelled { visible = true }
            }
    }
}

private struct MediaLibraryPlayButtons: View {
    let width: CGFloat
    let playAll: () -> Void
    let shuffle: () -> Void
    @ScaledMetric(relativeTo: .headline) private var pairWidth: CGFloat = 304
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let stack = width < pairWidth || type.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        stack {
            Button(action: playAll) { Label("Play All", systemImage: "play.fill") }
                .buttonStyle(WharfPrimaryButtonStyle(minHeight: 46))
            Button(action: shuffle) {
                Label("Shuffle", systemImage: "shuffle")
                    .font(.headline).foregroundStyle(WharfColor.accent)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(WharfColor.dynamic(light: 0xE9F1FB, dark: 0x23354A), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }
}
