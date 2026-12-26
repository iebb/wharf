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
    @State private var browsing = false
    @State private var chosenFolder: FolderRoute?
    @State private var showTransfers = false
    @State private var clearing = false
    @State private var opening: Task<Void, Never>?
    @State private var issue: OpenIssue?
    @State private var leadPreview: MediaLibraryArtwork.Preview?

    private enum OpenIssue { case changed, unavailable }

    var body: some View {
        Group {
            if library == .music {
                MusicHomeView(playerReturn: $playerReturn, query: $query, browsing: $browsing,
                              showTransfers: $showTransfers, clearing: $clearing,
                              openingHistory: opening != nil, play: { play($0) })
            } else {
                videos
            }
        }
        .navigationTitle(library.title)
        .navigationBarTitleDisplayMode(.large)
        .onDisappear { opening?.cancel(); opening = nil }
        .sheet(isPresented: $browsing, onDismiss: {
            guard let chosenFolder else { return }
            self.chosenFolder = nil
            openFolder(chosenFolder)
        }) {
            MediaLibraryFolderBrowser(library: library) { chosenFolder = $0 }
        }
        .sheet(isPresented: $showTransfers) { TransfersView() }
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

    private var videos: some View {
        let sections = MediaLibrarySections(library: .videos, entries: model.mediaHistory.entries,
                                            query: query, playerActive: false)
        let hasHistory = !sections.history.isEmpty
        let restoring = sections.isEmpty && model.mediaHistory.isRestoring
        // Resolve just the lead's existing local frame before laying out Videos.
        // A late thumbnail must not move all the other rows and their focus.
        let lead = sections.continuing.first
        let preparing = lead != nil && leadPreview?.id != lead?.id
        return GeometryReader { pane in
            let layout = MediaLibraryLayout(size: pane.size)
            historyList(sections, layout: layout, empty: sections.isEmpty && !restoring,
                        loading: restoring || preparing)
        }
        .frame(maxWidth: 730)
        .frame(maxWidth: .infinity)
        .task(id: lead?.id) {
            guard let lead else { leadPreview = nil; return }
            guard leadPreview?.id != lead.id else { return }
            let preview = await MediaLibraryArtwork.preview(for: lead, featured: true)
            if !Task.isCancelled { leadPreview = preview }
        }
        .toolbar { options(showBrowse: hasHistory, hasEntries: hasHistory) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BrowserDock(query: $query, prompt: String(localized: "Search Video History"),
                        showTransfers: $showTransfers, showsSearch: hasHistory || !query.isEmpty)
        }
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
                             empty: Bool, loading: Bool) -> some View {
        ScrollViewReader { proxy in
            List {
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
                        ForEach(sections.recent) { entry in
                            row(entry, featured: false, sections: sections, layout: layout)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .disabled(opening != nil)
            .scrollDismissesKeyboard(.immediately)
            .wharfEmptyState(when: empty, listIsEmpty: true) {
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
                let visible = sections.continuing + sections.recent
                guard let target = visible.first(where: { $0.id == id })?.id ?? visible.first?.id else {
                    playerReturn = nil
                    return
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

    private var emptyContent: some View {
        ContentUnavailableView {
            if !query.isEmpty { Label("No Results", systemImage: "magnifyingglass") }
            else { Label("No Recent Videos", systemImage: library.symbol) }
        } description: {
            if query.isEmpty {
                Text("Open a folder to play a video.")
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

    private func row(_ entry: MediaHistoryEntry, featured: Bool, sections: MediaLibrarySections,
                     layout: MediaLibraryLayout) -> some View {
        MediaLibraryRow(library: library, entry: entry, source: sections.source(for: entry, device: model.deviceName),
                        featured: featured, layout: layout, leadPreview: featured ? leadPreview : nil, focus: $focused,
                        optionsFocus: $focusedOptions, playlistRequest: .constant(nil),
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
