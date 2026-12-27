import SwiftUI

extension FolderViewStore {
    /// A library visit may supersede an explicit folder choice, but only an
    /// explicit change in View Options writes back to the per-folder store.
    func browsingChoice(_ location: LocationRef, path: String, initial: FolderViewChoice, libraryKind: MediaKind?) -> FolderViewChoice {
        if let libraryKind { return FolderPresentation.media(libraryKind).choice }
        return choice(location, path: path, initial: initial)
    }
}

/// The view a folder is shown with, its media sort and its thumbnails.
/// One per folder screen; the view is decided once the first page lists.
@MainActor @Observable
final class FolderMediaState {
    private(set) var choice: FolderViewChoice = .automatic
    /// Nil until the first page has listed.
    private(set) var presentation: FolderPresentation?
    /// What Automatic picked, for its "Showing …" subtitle.
    private(set) var automatic: FolderPresentation = .list
    var sort = MediaSortState() {
        didSet {
            if sort.photoLevel != oldValue.photoLevel { folders.setPhotoLevel(sort.photoLevel, location, path: path) }
        }
    }
    @ObservationIgnored let store = MediaFolderStore()
    @ObservationIgnored private var folders = FolderViewStore()
    @ObservationIgnored private var location: LocationRef = .local
    @ObservationIgnored private var path = ""
    @ObservationIgnored private var started = false
    @ObservationIgnored private var initial: FolderViewChoice = .automatic
    @ObservationIgnored private var listing = 0
    @ObservationIgnored private var libraryKind: MediaKind?
    /// A Telegram chat directory: List or Grid only, saved apart from folders.
    private(set) var isDirectory = false

    init() {}

    /// A Telegram chat directory with its saved List or Grid, ready before
    /// the screen first draws, so it never shows the folder choices.
    init(directory location: LocationRef, path: String) {
        self.location = location
        self.path = path
        started = true
        isDirectory = true
        choice = folders.directoryChoice(location, path: path)
        presentation = FolderPresentation(choice, fallback: .list)
    }

    var mediaKind: MediaKind? { presentation?.mediaKind }

    /// Call when the folder screen appears or its route changes. `initial`
    /// is the view with nothing saved (Telegram folders open in Grid).
    func begin(model: AppModel, location: LocationRef, path: String, initial: FolderViewChoice = .automatic,
               directory: Bool = false, libraryKind: MediaKind? = nil) {
        let changed = !started || self.location != location || !self.path.utf8.elementsEqual(path.utf8) || isDirectory != directory || self.libraryKind != libraryKind
        self.libraryKind = libraryKind
        started = true
        self.location = location
        self.path = path
        self.initial = initial
        isDirectory = directory
        if !directory { store.begin(model: model, location: location, path: path) }
        guard changed else { return }
        listing += 1
        choice = directory ? folders.directoryChoice(location, path: path)
            : folders.browsingChoice(location, path: path, initial: initial, libraryKind: libraryKind)
        presentation = directory ? FolderPresentation(choice, fallback: .list) : nil
        sort = MediaSortState(photoLevel: folders.photoLevel(location, path: path))
    }

    /// The first page has listed. Reads details already cached on this device
    /// first, so the photo order and month headers are right when drawn.
    func listed(_ items: [EngineItem], fallback: BrowserLayout) async {
        store.meter.listed(items: items.count)
        automatic = MediaClassifier.presentation(choice: .automatic, items: items, fallback: fallback)
        let next = MediaClassifier.presentation(choice: choice, items: items, fallback: fallback)
        listing += 1
        if let kind = next.mediaKind, presentation == nil {
            let request = listing
            await store.prepare(items, kind: kind)
            guard listing == request else { return }
        } else {
            store.reconcileMusic(items, active: mediaKind == .music)
        }
        if presentation == nil || choice != .automatic { presentation = next }
    }

    func choose(_ choice: FolderViewChoice, items: [EngineItem], fallback: BrowserLayout) {
        if isDirectory {
            let allowed = DirectoryView.allowed(choice)
            folders.setDirectoryChoice(allowed, location, path: path)
            self.choice = allowed
            presentation = FolderPresentation(allowed, fallback: .list)
            return
        }
        listing += 1
        folders.setChoice(choice, location, path: path, initial: initial)
        self.choice = choice
        automatic = MediaClassifier.presentation(choice: .automatic, items: items, fallback: fallback)
        presentation = MediaClassifier.presentation(choice: choice, items: items, fallback: fallback)
        if mediaKind == .music { store.reconcileMusic(items, active: true) }
    }

    /// The requested view before adapting to text size; until it's decided, the hand-picked or default layout.
    func current(fallback: BrowserLayout) -> FolderPresentation { presentation ?? FolderPresentation(choice, fallback: fallback) }
}

/// The View Options menu content: views, Sort By, and per-view options.
struct ViewOptionsMenu<ListSort: View>: View {
    let state: FolderMediaState
    let items: [EngineItem]
    let fallback: BrowserLayout
    /// Today's Sort By for List, Grid and Videos (Telegram's for every view).
    @ViewBuilder let listSort: () -> ListSort
    /// Telegram sorts by its own keys in every view.
    var ownsSort = true
    var allowedChoices: [FolderViewChoice] = FolderViewChoice.allCases
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private func showing(_ presentation: FolderPresentation) -> LocalizedStringKey {
        switch presentation {
        case .list: "Showing List"
        case .grid: "Showing Grid"
        case .media(.photos): "Showing Photos"
        case .media(.videos): "Showing Videos"
        case .media(.music): "Showing Music"
        }
    }

    var body: some View {
        if state.isDirectory { directoryBody } else { folderBody }
    }

    /// Chat directories: List and Grid with one checkmark on the view shown.
    /// Sort By stays in More.
    @ViewBuilder
    private var directoryBody: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        Picker(selection: Binding(get: { DirectoryView.effective(saved: state.choice, accessibilitySize: large) },
                                  set: { state.choose($0, items: items, fallback: fallback) })) {
            ForEach(allowedChoices) { choice in Label(choice.label, systemImage: choice.symbol).tag(choice) }
        } label: { Text("View Options") }
        .pickerStyle(.inline)
        if let note = DirectoryView.forcedListNote(saved: state.choice, accessibilitySize: large) {
            Section { Text(note) }
        }
    }

    @ViewBuilder
    private var folderBody: some View {
        @Bindable var state = state
        let kind = state.mediaKind
        let large = dynamicTypeSize.isAccessibilitySize
        let current = state.current(fallback: fallback)
        let selected: FolderViewChoice = state.choice == .automatic ? .automatic : current.effective(accessibilitySize: large).choice
        let automatic = state.choice == .automatic ? current : state.automatic
        // Toggles, not an inline Picker: a menu Picker row drops the second
        // Text, so Automatic would lose its "Showing …" subtitle.
        Section {
            ForEach(allowedChoices) { choice in
                Toggle(isOn: Binding(get: { selected == choice }, set: { if $0 { state.choose(choice, items: items, fallback: fallback) } })) {
                    if choice == .automatic {
                        Text(choice.label)
                        Text(showing(automatic.effective(accessibilitySize: large)))
                        Image(systemName: choice.symbol)
                    } else {
                        Label(choice.label, systemImage: choice.symbol)
                    }
                }
            }
        }

        if let note = current.forcedListNote(accessibilitySize: large) {
            Section { Text(note) }
        }

        Menu {
            if ownsSort && kind == .photos {
                Picker("Sort By", selection: $state.sort.photoKey) {
                    ForEach(MediaSortKey.options(for: .photos)) { key in Text(key.label).tag(key) }
                }
                Picker("Order", selection: $state.sort.photoDirection) {
                    ForEach(SortDirection.allCases) { direction in Text(direction.label).tag(direction) }
                }
            } else if ownsSort && kind == .music {
                Picker("Sort By", selection: $state.sort.musicKey) {
                    ForEach(MediaSortKey.options(for: .music)) { key in Text(key.label).tag(key) }
                }
                Picker("Order", selection: $state.sort.musicDirection) {
                    ForEach(SortDirection.allCases) { direction in Text(direction.label).tag(direction) }
                }
            } else {
                listSort()
            }
        } label: { Label("Sort By", systemImage: "arrow.up.arrow.down") }

        if kind == .photos {
            Section {
                Button("Larger Thumbnails", systemImage: "plus.magnifyingglass") { state.sort.photoLevel = PhotoDensity.clamp(state.sort.photoLevel - 1) }
                    .disabled(state.sort.photoLevel == 0)
                Button("Smaller Thumbnails", systemImage: "minus.magnifyingglass") { state.sort.photoLevel = PhotoDensity.clamp(state.sort.photoLevel + 1) }
                    .disabled(state.sort.photoLevel == PhotoDensity.targets.count - 1)
            }
        }
        if kind == .music && ownsSort {
            Toggle("Group by Album", isOn: $state.sort.groupByAlbum)
        }
    }
}

/// The icon-only bar button for View Options.
struct ViewOptionsButton<ListSort: View>: View {
    let state: FolderMediaState
    let items: [EngineItem]
    let fallback: BrowserLayout
    @ViewBuilder let listSort: () -> ListSort
    var ownsSort = true
    var allowedChoices: [FolderViewChoice] = FolderViewChoice.allCases
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let current = state.current(fallback: fallback)
        let shown = current.effective(accessibilitySize: large).choice
        let note = current.forcedListNote(accessibilitySize: large)
        Menu {
            ViewOptionsMenu(state: state, items: items, fallback: fallback, listSort: listSort, ownsSort: ownsSort, allowedChoices: allowedChoices)
        } label: {
            Image(systemName: shown.symbol).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("View Options")
        // The view in use, e.g. "Photos, Automatic".
        .accessibilityValue(state.choice == .automatic ? Text("\(Text(shown.label)), Automatic") : Text(shown.label))
        .accessibilityHint(note.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
        .accessibilityShowsLargeContentViewer { Label("View Options", systemImage: shown.symbol) }
    }
}
