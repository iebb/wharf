import SwiftUI

/// Sort and density for the media views of the folder on screen.
struct MediaSortState: Equatable {
    var photoKey: MediaSortKey = .date
    var photoDirection: SortDirection = .descending
    var musicKey: MediaSortKey = .fileName
    var musicDirection: SortDirection = .ascending
    var groupByAlbum = false
    var photoLevel = PhotoDensity.defaultLevel

    /// Tag-based music order needs every track's details.
    var needsAllTags: Bool { groupByAlbum || [.title, .artist, .album].contains(musicKey) }

    /// Only app-local music may extend an existing tag fill as search changes.
    func localTagFill(_ media: [EngineItem], kind: MediaKind, location: LocationRef, keepsIncomingOrder: Bool) -> [EngineItem] {
        location == .local && kind == .music && !keepsIncomingOrder && needsAllTags ? media : []
    }
}

enum MediaColor {
    /// The app accent; `scheme` is kept for existing callers.
    static func accent(_ scheme: ColorScheme) -> Color { WharfColor.accent }
    static let placeholder = Color(.systemGray6)
}

enum MediaText {
    static func duration(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return PlaybackText.time(seconds)
    }

    static func spokenDuration(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    static func modified(_ item: EngineItem) -> Date? {
        item.modTime.flatMap { try? Date($0, strategy: .iso8601) }
    }
}

/// Order and grouping of a media view, from the details known when it was drawn.
enum MediaOrdering {
    struct PhotoSection: Identifiable {
        var id: String
        var title: String?
        var items: [EngineItem]
    }

    static func photos(_ items: [EngineItem], sort: MediaSortState, known: [String: MediaDetails], calendar: Calendar = .current) -> [PhotoSection] {
        guard sort.photoKey == .date else {
            let sorted = FileSort.apply(items, key: sort.photoKey.fileSortKey ?? .name, direction: sort.photoDirection)
            return [PhotoSection(id: "all", title: nil, items: sorted)]
        }
        let dates = Dictionary(items.map { ($0.path, known[$0.path]?.date ?? MediaText.modified($0)) }, uniquingKeysWith: { first, _ in first })
        let sorted = items.sorted { a, b in
            switch (dates[a.path] ?? nil, dates[b.path] ?? nil) {
            case let (x?, y?) where x != y: return sort.photoDirection == .ascending ? x < y : x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        var sections: [PhotoSection] = []
        for item in sorted {
            let date = dates[item.path] ?? nil
            let id = date.map { let c = calendar.dateComponents([.year, .month], from: $0); return "\(c.year ?? 0)-\(c.month ?? 0)" } ?? "none"
            if sections.last?.id == id { sections[sections.count - 1].items.append(item) }
            else {
                let title = date.map { $0.formatted(.dateTime.month(.wide).year()) } ?? String(localized: "No Date")
                sections.append(PhotoSection(id: id, title: title, items: [item]))
            }
        }
        return sections
    }

    /// A month's photos in lines of `columns`. A line's identity is its month
    /// and its photos (FolderGrid.Line).
    static func lines(_ section: PhotoSection, columns: Int) -> [FolderGrid.Line<EngineItem>] {
        FolderGrid.chunks(section.items, columns: columns, section: "photos:" + section.id)
    }

    static func photoRowID(for path: String, in sections: [PhotoSection], columns: Int) -> String? {
        for section in sections {
            for line in lines(section, columns: columns) where line.items.contains(where: { $0.path.utf8.elementsEqual(path.utf8) }) {
                return line.id
            }
        }
        return nil
    }

    /// Recompute the line from the current, filtered listing. The previous
    /// width, month, and neighbors may all have changed while viewing.
    static func photoReturnRow(_ file: FileRef, visible: [EngineItem], sort: MediaSortState,
                               known: [String: MediaDetails], width: CGFloat) -> String? {
        let media = visible.filter { MediaKind.of($0) == .photos }
        guard file.handle == nil, file.musicScope?.isCurrent != false, media.contains(where: {
            $0.path.utf8.elementsEqual(file.name.utf8) && $0.name.utf8.elementsEqual(file.name.utf8)
                && ($0.hasSize ? $0.size : nil) == file.size && $0.modTime == file.modTime && $0.musicScope === file.musicScope
        }) else { return nil }
        return photoRowID(for: file.name, in: photos(media, sort: sort, known: known),
                          columns: PhotoDensity.columns(width: width, level: sort.photoLevel))
    }

    struct AlbumKey: Hashable {
        let name: String?
        let albumArtist: String?
    }

    struct AlbumGroup: Identifiable {
        var id: AlbumKey
        var album: String?
        var artist: String?
        var year: Int?
        var tracks: [EngineItem]
    }

    static func title(_ item: EngineItem, _ known: [String: MediaDetails]) -> String { known[item.path]?.title ?? item.name }

    /// Unknown values sort last in either direction.
    private static func compareOptional(_ a: String?, _ b: String?, ascending: Bool) -> Bool? {
        switch (a, b) {
        case let (x?, y?):
            let result = x.localizedStandardCompare(y)
            if result == .orderedSame { return nil }
            return (result == .orderedAscending) == ascending
        case (_?, nil): return true
        case (nil, _?): return false
        default: return nil
        }
    }

    static func tracks(_ items: [EngineItem], sort: MediaSortState, known: [String: MediaDetails]) -> [EngineItem] {
        let ascending = sort.musicDirection == .ascending
        return items.sorted { a, b in
            let da = known[a.path], db = known[b.path]
            let primary: Bool?
            switch sort.musicKey {
            case .title: primary = compareOptional(title(a, known), title(b, known), ascending: ascending)
            case .artist: primary = compareOptional(da?.artist, db?.artist, ascending: ascending)
                ?? compareOptional(title(a, known), title(b, known), ascending: true)
            case .album: primary = compareOptional(da?.album, db?.album, ascending: ascending) ?? trackOrder(da, db)
            default: primary = compareOptional(a.name, b.name, ascending: ascending)
            }
            return primary ?? (a.name.localizedStandardCompare(b.name) == .orderedAscending)
        }
    }

    private static func trackOrder(_ a: MediaDetails?, _ b: MediaDetails?) -> Bool? {
        let discA = a?.disc ?? 1, discB = b?.disc ?? 1
        if discA != discB { return discA < discB }
        switch (a?.track, b?.track) {
        case let (x?, y?) where x != y: return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return nil
        }
    }

    static func albums(_ items: [EngineItem], sort: MediaSortState, known: [String: MediaDetails]) -> [AlbumGroup] {
        var groups: [AlbumKey: AlbumGroup] = [:]
        for item in items {
            let details = known[item.path]
            let album = AudioTags.cleaned(details?.album)
            // Track artists can vary across a compilation. An untitled album
            // belongs to the catch-all even if an album artist is known.
            let artist = album == nil ? nil : AudioTags.cleaned(details?.albumArtist)
            let id = AlbumKey(name: album?.lowercased(), albumArtist: artist?.lowercased())
            groups[id, default: AlbumGroup(id: id, album: album, artist: artist, tracks: [])].tracks.append(item)
        }
        let ascending = sort.musicKey != .album || sort.musicDirection == .ascending
        var result = groups.values.sorted { a, b in
            compareOptional(a.album, b.album, ascending: ascending)
                ?? ((a.id.name ?? "", a.id.albumArtist ?? "") < (b.id.name ?? "", b.id.albumArtist ?? ""))
        }
        for index in result.indices {
            let tracks = result[index].tracks.sorted { a, b in
                trackOrder(known[a.path], known[b.path]) ?? (a.name.localizedStandardCompare(b.name) == .orderedAscending)
            }
            result[index].tracks = tracks
            guard result[index].album != nil else { continue }
            if result[index].artist == nil {
                let artists = Set(tracks.map { AudioTags.cleaned(known[$0.path]?.artist) })
                if artists.count == 1, let only = artists.first { result[index].artist = only }
            }
            result[index].year = tracks.lazy.compactMap { known[$0.path]?.year }.first
        }
        return result
    }

    /// The header and every row use the same filtered, displayed sequence.
    static func music(_ media: [EngineItem], sort: MediaSortState, known: [String: MediaDetails],
                      keepsIncomingOrder: Bool) -> (groups: [AlbumGroup]?, tracks: [EngineItem]) {
        if keepsIncomingOrder { return (nil, media) }
        if sort.groupByAlbum {
            let groups = albums(media, sort: sort, known: known)
            return (groups, groups.flatMap(\.tracks))
        }
        return (nil, tracks(media, sort: sort, known: known))
    }
}

/// A non-observed record of which photos are on screen, for keeping the
/// photo under the fingers in view when the density changes.
@MainActor
final class VisiblePhotos {
    var paths: Set<String> = []
}

/// Rows of the Photos, Videos or Music view inside the folder's List.
struct MediaFolderSections<OtherRow: View, Actions: View, Options: View>: View {
    @EnvironmentObject private var viewer: ViewerCenter
    @State private var playlistRequest: PlaylistTrackRequest?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// In a lazy stack rather than a List (a folder's Photos and Videos): the
    /// List row insets below don't apply, so they are padding instead.
    @Environment(\.tiledLayout) private var tiled

    let kind: MediaKind
    /// Filtered by search; folders first, in the list's sort order.
    let items: [EngineItem]
    // Telegram's paged/filtered message listings cannot establish an exact
    // sidecar name without the resolver's independent uniqueness search.
    var lyricsLinks = MusicLyricsLinks()
    let location: LocationRef
    let directory: String
    /// The view was chosen by hand (an empty match gets its own message).
    let handPicked: Bool
    /// False while more pages may follow, so the track count isn't shown yet.
    var countKnown = true
    /// Telegram keeps its own Date Sent order.
    var keepsIncomingOrder = false
    let store: MediaFolderStore
    let width: CGFloat
    @Binding var sort: MediaSortState
    var proxy: ScrollViewProxy?
    var photoFocus: AccessibilityFocusState<String?>.Binding? = nil
    let selecting: Bool
    let isSelected: (EngineItem) -> Bool
    let toggle: (EngineItem) -> Void
    let open: (EngineItem, [EngineItem]) -> Void
    let play: ([EngineItem]) -> Void
    var musicSave: TelegramCacheAction? = nil
    @ViewBuilder let actions: (EngineItem) -> Actions
    @ViewBuilder let otherRow: (EngineItem) -> OtherRow
    @ViewBuilder let options: () -> Options

    @State private var pinchBase: CGFloat = 1
    @State private var visible = VisiblePhotos()

    private var media: [EngineItem] { items.filter { MediaKind.of($0) == kind } }
    private var others: [EngineItem] { items.filter { MediaKind.of($0) != kind } }

    var body: some View {
        let media = media
        let _ = store.revision
        // A visible row can finish after the folder fill skips its busy slot.
        let _ = kind == .music && sort.needsAllTags && !keepsIncomingOrder ? store.musicRevision : nil
        Group {
            if media.isEmpty {
                if handPicked && !others.isEmpty { noMatches }
            } else {
                switch kind {
                case .photos: photos(media)
                case .videos: videos(media)
                case .music:
                    // Keep the draft with the section, not a recyclable song row.
                    music(media).playlistTrackSheet($playlistRequest)
                }
            }
            otherItems
        }
        .onChange(of: sort.needsAllTags, initial: true) { _, needs in
            // Don't expand provider work in response to search or arriving tags.
            if needs && kind == .music && !keepsIncomingOrder && location != .local { store.fill(media, kind: kind) }
        }
        .onChange(of: sort.localTagFill(media, kind: kind, location: location, keepsIncomingOrder: keepsIncomingOrder), initial: true) { _, eligible in
            if location == .local { store.fillLocalMusic(eligible) }
        }
        .onChange(of: sort.photoKey, initial: true) { _, key in
            // Month headers need every photo's capture date, not only the ones
            // scrolled into view, or a photo's month depends on what was read.
            if key == .date && kind == .photos && !keepsIncomingOrder { store.fill(media, kind: kind) }
        }
    }

    /// Ordinary media rows own Open so the menu uses the same siblings as
    /// the tap. Telegram supplies its own message actions, including Open.
    @ViewBuilder private func rowActions(_ item: EngineItem, present: @escaping () -> Void) -> some View {
        if !keepsIncomingOrder {
            Button("Open", action: present)
        }
        actions(item)
    }

    // MARK: Photos

    private var columns: Int { PhotoDensity.columns(width: max(width, 1), level: sort.photoLevel) }

    private func photoSections(_ media: [EngineItem]) -> [MediaOrdering.PhotoSection] {
        keepsIncomingOrder
            ? (sort.photoKey == .date ? MediaOrdering.photos(media, sort: sort, known: [:]) : [.init(id: "all", title: nil, items: media)])
            : MediaOrdering.photos(media, sort: sort, known: store.known)
    }

    /// Photos moving between months (as capture dates arrive) never reuse a line.
    private func photoLines(_ section: MediaOrdering.PhotoSection, columns: Int) -> [FolderGrid.Line<EngineItem>] {
        MediaOrdering.lines(section, columns: columns)
    }

    @ViewBuilder
    private func photos(_ media: [EngineItem]) -> some View {
        let sections = photoSections(media)
        let ordered = sections.flatMap(\.items)
        let columns = columns
        let side = max(1, ((width - PhotoDensity.gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down))
        ForEach(sections) { section in
            if tiled, section.title != nil { SectionTopSpacing() }
            Section {
                ForEach(photoLines(section, columns: columns)) { line in
                    HStack(spacing: PhotoDensity.gap) {
                        ForEach(line.items) { item in photoCell(item, side: side, ordered: ordered) }
                    }
                    // A trailing Spacer would add one more gap and push the row off-centre.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: side)
                    .padding(.bottom, tiled ? PhotoDensity.gap : 0)
                    .id(line.id)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: PhotoDensity.gap, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color(.systemBackground))
                    .simultaneousGesture(pinch(ordered))
                }
            } header: {
                if let title = section.title {
                    Text(verbatim: title).font(.headline).foregroundStyle(Color.primary).textCase(nil)
                        .frame(minHeight: 44, alignment: .leading)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                        .modifier(PinnedHeaderBackground(active: tiled))
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
        .sensoryFeedback(.selection, trigger: sort.photoLevel)
    }

    @ViewBuilder
    private func photoCell(_ item: EngineItem, side: CGFloat, ordered: [EngineItem]) -> some View {
        let present = { open(item, ordered) }
        let cell = Button {
            if selecting { toggle(item) } else { present() }
        } label: {
            PhotoCell(item: item, slot: store.slot(for: item), side: side, level: sort.photoLevel,
                      selecting: selecting, selected: isSelected(item))
        }
        .buttonStyle(.plain)
        .contextMenu { rowActions(item, present: present) }
        .accessibilityAddTraits(isSelected(item) ? [.isSelected] : [])
        .accessibilityAction(named: Text("Larger Thumbnails")) { setLevel(sort.photoLevel - 1, anchor: nil, ordered: ordered) }
        .accessibilityAction(named: Text("Smaller Thumbnails")) { setLevel(sort.photoLevel + 1, anchor: nil, ordered: ordered) }
        .onAppear { visible.paths.insert(item.path) }
        .onDisappear { visible.paths.remove(item.path) }
        .task(id: item.path) { await store.load(item, kind: .photos) }
        if let photoFocus { cell.accessibilityFocused(photoFocus, equals: item.path) }
        else { cell }
    }

    private func pinch(_ ordered: [EngineItem]) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let ratio = value.magnification / pinchBase
                if ratio > 1.25, sort.photoLevel > 0 {
                    pinchBase = value.magnification
                    setLevel(sort.photoLevel - 1, anchor: middleVisible(ordered), ordered: ordered)
                } else if ratio < 0.8, sort.photoLevel < PhotoDensity.targets.count - 1 {
                    pinchBase = value.magnification
                    setLevel(sort.photoLevel + 1, anchor: middleVisible(ordered), ordered: ordered)
                }
            }
            .onEnded { _ in pinchBase = 1 }
    }

    private func middleVisible(_ ordered: [EngineItem]) -> EngineItem? {
        let shown = ordered.filter { visible.paths.contains($0.path) }
        return shown.isEmpty ? nil : shown[shown.count / 2]
    }

    private func setLevel(_ level: Int, anchor: EngineItem?, ordered: [EngineItem]) {
        let clamped = PhotoDensity.clamp(level)
        guard clamped != sort.photoLevel else { return }
        withAnimation(reduceMotion ? nil : .spring(duration: 0.25)) { sort.photoLevel = clamped }
        if let anchor, let id = MediaOrdering.photoRowID(for: anchor.path, in: photoSections(ordered), columns: columns) {
            DispatchQueue.main.async { proxy?.scrollTo(id, anchor: .center) }
        }
    }

    // MARK: Videos

    private var videoColumns: Int {
        if dynamicTypeSize.isAccessibilitySize { return 1 }
        let minimum: CGFloat = sizeClass == .regular ? 220 : 160
        return max(2, Int(((width - 40 + 16) / (minimum + 16)).rounded(.down)))
    }

    @ViewBuilder
    private func videos(_ media: [EngineItem]) -> some View {
        let columns = videoColumns
        let gap: CGFloat = width < 360 ? 12 : 16
        let cell = max(1, (width - 40 - gap * CGFloat(columns - 1)) / CGFloat(columns))
        ForEach(FolderGrid.chunks(media, columns: columns, section: "videos")) { line in
            HStack(alignment: .top, spacing: gap) {
                ForEach(line.items) { item in
                    let present = { open(item, media) }
                    Button {
                        if selecting { toggle(item) } else { present() }
                    } label: {
                        VideoCell(item: item, slot: store.slot(for: item), width: cell, selecting: selecting, selected: isSelected(item))
                    }
                    .buttonStyle(.plain)
                    .contextMenu { rowActions(item, present: present) }
                    .accessibilityAddTraits(isSelected(item) ? [.isSelected] : [])
                    .task(id: item.path) { await store.load(item, kind: .videos) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(tiled ? EdgeInsets(top: 0, leading: 20, bottom: 24, trailing: 20) : EdgeInsets())
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 24, trailing: 20))
            .listRowSeparator(.hidden)
        }
    }

    // MARK: Music

    @ViewBuilder
    private func music(_ media: [EngineItem]) -> some View {
        let order = MediaOrdering.music(media, sort: sort, known: store.known, keepsIncomingOrder: keepsIncomingOrder)
        let tracks = order.tracks
        let columns = width >= 700 && !dynamicTypeSize.isAccessibilitySize
        MusicHeader(tracks: tracks, countKnown: countKnown, selecting: selecting, play: play)
            .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 20, trailing: 20))
            .listRowSeparator(.hidden)
        if let groups = order.groups {
            ForEach(groups) { group in
                Section {
                    ForEach(group.tracks) { item in trackRow(item, queue: tracks, albumArtist: group.artist, grouped: true, columns: false) }
                } header: {
                    // Unknown Album is a catch-all, not a shared recording.
                    let artwork = group.album == nil ? nil : group.tracks.lazy.compactMap { store.slot(for: $0).thumbnail }.first
                    AlbumHeader(group: group, artwork: artwork)
                }
            }
        } else {
            if columns { MusicColumnsHeader(sort: $sort, selecting: selecting) }
            ForEach(tracks) { item in trackRow(item, queue: tracks, albumArtist: nil, grouped: false, columns: columns) }
        }
    }

    private func trackRow(_ item: EngineItem, queue: [EngineItem], albumArtist: String?, grouped: Bool, columns: Bool) -> some View {
        let source = TrackRowSource(file: FileRef(item, location: location, directory: directory), telegram: keepsIncomingOrder)
        let selected = selecting && isSelected(item)
        let present = { open(item, queue) }
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if selecting { toggle(item) } else { present() }
            } label: {
                PlaybackTrackRow(item: item, source: source, store: store,
                                 slot: keepsIncomingOrder ? nil : store.slot(for: item), grouped: grouped,
                                 columns: columns, albumArtist: albumArtist, hasLinkedLyrics: lyricsLinks.hasSidecar(for: item),
                                 selecting: selecting, selected: selected)
            }
            .buttonStyle(.plain)
            .contextMenu {
                playlistActions(item, file: source.file)
                rowActions(item, present: present)
            }
            .accessibilityActions {
                playlistActions(item, file: source.file)
                if keepsIncomingOrder && !selecting { actions(item) }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !selecting {
                    Button("Play", systemImage: "play.fill", action: present)
                        .tint(WharfColor.primaryAction)
                }
            }
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            if let musicSave { TelegramCacheStatus(action: musicSave, file: source.file) }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .task(id: source.slotKey) {
            guard source.slotKey != nil, !Task.isCancelled else { return }
            await store.load(item, kind: .music)
        }
    }

    @ViewBuilder private func playlistActions(_ item: EngineItem, file: FileRef) -> some View {
        let details = keepsIncomingOrder ? nil : store.slot(for: item).details
        if !selecting, viewer.model.localPlaylists.canAdd(file, version: details?.playlistVersion) {
            let title = MusicTitle.display(metadata: file.audio?.title ?? details?.title, filename: file.name)
            PlaylistTrackActions(title: title) { destination in
                let track = viewer.model.localPlaylists.track(for: file, version: details?.playlistVersion,
                                                              title: details?.title, artist: details?.artist,
                                                              duration: details?.duration)
                playlistRequest = PlaylistTrackRequest(destination: destination, track: track)
            }
        }
    }

    // MARK: Other Items and empty match

    @ViewBuilder
    private var otherItems: some View {
        let others = others
        if !others.isEmpty {
            if tiled { SectionTopSpacing() }
            Section {
                ForEach(others) { item in otherRow(item) }
            } header: {
                HStack(alignment: .firstTextBaseline) {
                    Text("Other Items").font(.title3.weight(.semibold)).foregroundStyle(Color.primary)
                    Spacer()
                    Text(others.count == 1 ? LocalizedStringKey("1 item") : "\(others.count) items").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                }
                .textCase(nil)
                .padding(.top, media.isEmpty ? 0 : 32)
                // Pinned, the header is opaque edge to edge so the rows
                // scrolling under it don't show through its title.
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.systemBackground))
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
        }
    }

    /// A row, not an overlay: the folder's other items are listed under it.
    private var noMatches: some View {
        WharfEmptyState(kind == .photos ? LocalizedStringKey("No Photos") : (kind == .videos ? "No Videos" : "No Music"),
                        systemImage: kind.symbol,
                        description: Text("Other items in this folder are below.")) {
            Menu { options() } label: { Text("View Options") }
                .wharfSecondaryButton()
        }
        .listRowSeparator(.hidden)
    }
}

/// The space a plain List leaves above each section header, which scrolls
/// away rather than pinning with the header.
struct SectionTopSpacing: View {
    var body: some View { Color.clear.frame(height: 22).accessibilityHidden(true) }
}

/// A pinned month header in a lazy stack: List's 20 pt inset and an opaque
/// band, so photos scrolling under it don't show through.
struct PinnedHeaderBackground: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active {
            content
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.systemBackground))
        } else {
            content
        }
    }
}

// MARK: - Cells

/// One immutable listing revision. Queue entries have their own UUIDs; neither
/// those nor display names identify the recording to show in this row.
struct TrackRowSource {
    let file: FileRef
    /// Telegram uses an independent session-bound, visible-only cover task.
    let slotKey: String?

    init(file: FileRef, telegram: Bool) {
        self.file = file
        slotKey = telegram ? nil : file.musicCacheKey
    }

    func matches(_ current: FileRef?) -> Bool {
        guard let current, current.matchesMusicItem(file) else { return false }
        // Hash only the playing candidate. Even equivalent Unicode spellings
        // can be different recordings on a byte-sensitive file server.
        guard let slotKey else { return true }
        return current.musicCacheKey == slotKey
    }
}

/// A track row that marks the track now playing. It observes playback itself,
/// so the sections around it don't filter, sort and lay out the folder again
/// on every playback tick.
private struct PlaybackTrackRow: View {
    @EnvironmentObject private var playback: PlaybackController
    let item: EngineItem
    let source: TrackRowSource
    let store: MediaFolderStore
    let slot: MediaSlot?
    let grouped: Bool
    let columns: Bool
    let albumArtist: String?
    let hasLinkedLyrics: Bool
    let selecting: Bool
    let selected: Bool

    @State private var artworkVisible = false
    @State private var loadedArtwork: (id: TelegramMusicArtworkTaskID, image: UIImage)? = nil

    var body: some View {
        let file = source.file
        let current = playback.phase == .ready && source.matches(playback.current)
        let active = current ? playback.musicPresentation(for: file) : nil
        // A Telegram listing with a revision must match the opened document.
        // Untagged rows can still show transport state, never unverified tags.
        let nowPlaying = current && (file.audio?.revisionKey == nil || active != nil)
        let activeTags = active.map { EngineAudioMetadata(title: $0.title, artist: $0.artist, duration: $0.duration, artworkKey: nil) }
        let telegram = source.slotKey == nil
        let visibleID = telegram && artworkVisible ? store.telegramMusicArtworkTaskID(for: item) : nil
        let thumbnail = telegram ? (loadedArtwork?.id == visibleID ? loadedArtwork?.image : nil) : slot?.thumbnail
        TrackRow(filename: item.name, details: slot?.details, active: activeTags,
                 telegram: telegram ? TelegramTrackPresentation(filename: item.name, listing: store.telegramMusicMetadata(for: item), active: activeTags) : nil,
                 artwork: active?.artwork ?? thumbnail, grouped: grouped, columns: columns, albumArtist: albumArtist,
                 hasLinkedLyrics: hasLinkedLyrics, nowPlaying: nowPlaying, playing: nowPlaying && playback.isPlaying, buffering: nowPlaying && playback.isBuffering,
                 selecting: selecting, selected: selected)
            // Observe the whole row, even before it has a cover ID. A List can
            // prepare offscreen rows; those must never request a Telegram cover.
            .onScrollVisibilityChange(threshold: 0.01) { visible in
                guard telegram else { return }
                artworkVisible = visible
                if !visible { loadedArtwork = nil }
            }
            .onDisappear {
                artworkVisible = false
                loadedArtwork = nil
            }
            .task(id: visibleID) {
                guard telegram, !Task.isCancelled else { return }
                if loadedArtwork?.id != visibleID { loadedArtwork = nil }
                guard let id = visibleID, artworkVisible else { return }
                let image = await store.loadTelegramMusicArtwork(item, id: id)
                guard let image, !Task.isCancelled, artworkVisible,
                      store.telegramMusicArtworkTaskID(for: item) == id else { return }
                loadedArtwork = (id, image)
                playback.useAvailableMusicCover(for: file)
            }
    }
}

/// The selected mark over a photo or video (bottom-trailing on both).
private struct SelectionBadge: View {
    var body: some View { WharfSelectionBadge(selected: true) }
}

struct PhotoCell: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: EngineItem
    let slot: MediaSlot
    let side: CGFloat
    let level: Int
    let selecting: Bool
    let selected: Bool

    var body: some View {
        ZStack {
            MediaColor.placeholder
            if let thumbnail = slot.thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFill()
                    .frame(width: side, height: side).clipped()
                    .transition(.opacity)
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "photo").font(.system(size: level >= 3 ? 16 : 22)).foregroundStyle(.secondary)
                    if level <= 1 {
                        Text(verbatim: item.name).font(.caption2).foregroundStyle(WharfColor.mutedForeground)
                            .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
                            .padding(.horizontal, 6)
                    }
                }
            }
            if selected {
                (colorScheme == .dark ? Color.black.opacity(0.3) : Color.white.opacity(0.25))
                SelectionBadge().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(5)
            }
        }
        .frame(width: side, height: side)
        .clipped()
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: slot.thumbnail != nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(item.name), photo"))
        .accessibilityValue(Text(slot.details?.date.map { $0.formatted(date: .long, time: .omitted) } ?? ""))
    }
}

struct VideoCell: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    let item: EngineItem
    let slot: MediaSlot
    let width: CGFloat
    let selecting: Bool
    let selected: Bool

    private var detail: String {
        var parts: [String] = []
        if item.hasSize { parts.append(FileText.bytes(item.size)) }
        if let date = MediaText.modified(item) { parts.append(date.formatted(date: .abbreviated, time: .omitted)) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let duration = slot.details?.duration
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                MediaColor.placeholder
                if let thumbnail = slot.thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                        .frame(width: width, height: width * 9 / 16).clipped()
                        .transition(.opacity)
                } else {
                    Image(systemName: "film").font(.system(size: 28)).foregroundStyle(.secondary)
                }
                if selected { colorScheme == .dark ? Color.black.opacity(0.3) : Color.white.opacity(0.25) }
            }
            .frame(width: width, height: width * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                if let text = MediaText.duration(duration) {
                    Text(verbatim: text).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.vertical, 3).padding(.horizontal, 6)
                        .background(.black.opacity(0.6), in: .capsule)
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomTrailing) { if selected { SelectionBadge().padding(5) } }
            Text(verbatim: item.name).font(.subheadline).foregroundStyle(.primary)
                .lineLimit(2).truncationMode(.middle)
            if !detail.isEmpty {
                // Two lines at accessibility sizes, or the date is cut off.
                Text(verbatim: detail).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            }
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: slot.thumbnail != nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(MediaText.spokenDuration(duration).map { Text("\(item.name), video, \($0)") } ?? Text("\(item.name), video"))
    }
}

struct MusicHeader: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let tracks: [EngineItem]
    let countKnown: Bool
    let selecting: Bool
    let play: ([EngineItem]) -> Void

    func playAll(shuffled: Bool = false) {
        guard !selecting else { return }
        play(shuffled ? tracks.shuffled() : tracks)
    }

    var body: some View {
        let accent = MediaColor.accent(colorScheme)
        let buttons = Group {
            Button { playAll() } label: {
                Label("Play All", systemImage: "play.fill").font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(.white)
                    // The same fill in Dark Mode: the lighter accent fails contrast under white.
                    .background(WharfColor.primaryAction, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            Button { playAll(shuffled: true) } label: {
                Label("Shuffle", systemImage: "shuffle").font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(accent)
                    .background(accent.opacity(colorScheme == .dark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        .disabled(selecting)
        .opacity(selecting ? 0.5 : 1)
        VStack(alignment: .leading, spacing: 16) {
            if countKnown {
                Text(tracks.count == 1 ? LocalizedStringKey("1 track") : "\(tracks.count) tracks").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
            }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 12) { buttons }
            } else {
                HStack(spacing: 12) { buttons }
            }
        }
    }
}

struct TrackRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var contrast
    let filename: String
    let details: MediaDetails?
    let active: EngineAudioMetadata?
    let telegram: TelegramTrackPresentation?
    let artwork: UIImage?
    let grouped: Bool
    let columns: Bool
    let albumArtist: String?
    let hasLinkedLyrics: Bool
    let nowPlaying: Bool
    let playing: Bool
    let buffering: Bool
    let selecting: Bool
    let selected: Bool
    var playlistSource: String? = nil
    var playlistUnavailable = false
    @ScaledMetric(relativeTo: .subheadline) private var timeWidth: CGFloat = 64

    private var title: String {
        telegram?.title ?? MusicTitle.display(metadata: AudioTags.cleaned(details?.title) ?? active?.title, filename: filename)
    }
    private var artist: String? {
        if let telegram { return telegram.artist }
        return AudioTags.cleaned(details?.artist) ?? AudioTags.cleaned(active?.artist)
    }
    private var album: String? { AudioTags.cleaned(details?.album) }
    private var duration: Double? {
        if let telegram { return telegram.duration }
        return TelegramTrackPresentation.validDuration(details?.duration) ?? active?.duration
    }
    private var inlineTime: Bool { telegram != nil && !columns && !dynamicTypeSize.isAccessibilitySize && !nowPlaying }
    private var subtitle: String? {
        if inlineTime { return telegram?.subtitle }
        if grouped { return artist == albumArtist ? nil : artist }
        let parts = [artist, album].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder private var metadataLine: some View {
        if inlineTime, let artist, let time = MediaText.duration(duration) {
            // Truncate only the artist, not the time at the end of a long name.
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: artist).lineLimit(1)
                Text(verbatim: "·").fixedSize()
                Text(verbatim: time).monospacedDigit().fixedSize()
            }
        } else if let subtitle {
            Text(verbatim: subtitle).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
        }
    }

    private var spokenLabel: Text {
        let parts: [String?] = [title, artist, album, MediaText.spokenDuration(duration),
                                hasLinkedLyrics ? String(localized: "Linked lyrics") : nil]
        return Text(verbatim: parts.compactMap { $0 }.joined(separator: ", "))
    }

    private var spokenState: Text {
        guard nowPlaying else { return Text(verbatim: "") }
        if buffering { return Text("Buffering…") }
        return playing ? Text("Playing") : Text("Paused")
    }

    @ViewBuilder private var trailing: some View {
        if nowPlaying {
            Group {
                if buffering { ProgressView().controlSize(.small) }
                else {
                    Image(systemName: PlaybackIndicator.symbol(playing: playing))
                }
            }
            .foregroundStyle(MediaColor.accent(colorScheme))
        } else if !inlineTime, let text = MediaText.duration(duration) {
            Text(verbatim: text).font(.subheadline.monospacedDigit()).foregroundStyle(WharfColor.mutedForeground)
                .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
        }
    }

    private var titleText: some View {
        Text(verbatim: title).font(.body.weight(.semibold))
            .foregroundStyle(nowPlaying ? MediaColor.accent(colorScheme) : Color.primary)
            .truncationMode(.middle)
    }

    private var lyricsBadge: some View {
        let dark = colorScheme == .dark
        let ink = dark ? Color(red: 229 / 255, green: 229 / 255, blue: 234 / 255)
            : Color(red: 69 / 255, green: 70 / 255, blue: 77 / 255)
        let background = dark ? Color(red: 44 / 255, green: 44 / 255, blue: 46 / 255)
            : Color(red: 234 / 255, green: 237 / 255, blue: 240 / 255)
        return Text(verbatim: "LRC").font(.caption2.weight(.semibold))
            .foregroundStyle(contrast == .increased ? Color.primary : ink)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(background, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .fixedSize()
            .accessibilityHidden(true)
    }

    @ViewBuilder private var titleWithBadge: some View {
        if hasLinkedLyrics {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    titleText.lineLimit(1).fixedSize()
                    lyricsBadge
                }
                VStack(alignment: .leading, spacing: 4) {
                    titleText.lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    lyricsBadge
                }
            }
        } else {
            titleText.lineLimit(playlistSource != nil ? nil : (dynamicTypeSize.isAccessibilitySize ? 3 : 1))
        }
    }

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize || (playlistSource != nil && dynamicTypeSize >= .xLarge)
        HStack(alignment: large ? .top : .center, spacing: 12) {
            if selecting {
                WharfSelectionMark(selected: selected)
            }
            if grouped {
                Text(verbatim: details?.track.map(String.init) ?? "").font(.subheadline.monospacedDigit())
                    .foregroundStyle(WharfColor.mutedForeground).frame(width: 28, alignment: .trailing)
            } else {
                MusicSleeve(image: artwork, side: columns ? 40 : (large ? 56 : 52), radius: columns ? 6 : 9)
                    .accessibilityHidden(true)
            }
            if columns {
                titleWithBadge.frame(maxWidth: .infinity, alignment: .leading)
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                // Leading, as the column headings: the default centres the text in its column.
                Text(verbatim: artist ?? "").font(.subheadline).foregroundStyle(WharfColor.mutedForeground).lineLimit(1)
                    .containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length * 0.22 }
                Text(verbatim: album ?? "").font(.subheadline).foregroundStyle(WharfColor.mutedForeground).lineLimit(1)
                    .containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length * 0.26 }
                ZStack { trailing }.frame(width: timeWidth, alignment: .trailing)
            } else {
                VStack(alignment: .leading, spacing: large ? 4 : 2) {
                    titleWithBadge
                    if let playlistSource {
                        if let artist { Text(verbatim: artist).font(.footnote).foregroundStyle(WharfColor.mutedForeground) }
                        Text(verbatim: playlistSource).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                        if playlistUnavailable { Text("Unavailable").font(.footnote).foregroundStyle(WharfColor.error) }
                    } else {
                        metadataLine.font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    }
                    if large { trailing }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                if !large { trailing }
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityValue(spokenState)
    }
}

private struct AlbumHeader: View {
    let group: MediaOrdering.AlbumGroup
    let artwork: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            MusicSleeve(image: artwork, side: 64, radius: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: group.album ?? String(localized: "Unknown Album")).font(.headline).foregroundStyle(Color.primary)
                let artist = [group.artist, group.year.map(String.init)].compactMap { $0 }.joined(separator: " · ")
                if !artist.isEmpty { Text(verbatim: artist).font(.subheadline).foregroundStyle(WharfColor.mutedForeground) }
            }
            Spacer(minLength: 0)
        }
        .textCase(nil)
        .padding(.top, 24).padding(.bottom, 12)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// How a Music column heading shows and speaks the sort it stands for.
enum MusicColumnHeading {
    /// The chevron after the active heading; none on the others.
    static func chevron(active: Bool, direction: SortDirection) -> String? {
        guard active else { return nil }
        return direction == .ascending ? "chevron.up" : "chevron.down"
    }

    /// The spoken value of the active heading; none on the others.
    static func value(active: Bool, direction: SortDirection) -> LocalizedStringResource? {
        guard active else { return nil }
        return direction == .ascending ? "Ascending" : "Descending"
    }
}

/// iPad column headings for the Music list; tapping one sorts by it.
private struct MusicColumnsHeader: View {
    @Binding var sort: MediaSortState
    let selecting: Bool
    @ScaledMetric(relativeTo: .subheadline) private var timeWidth: CGFloat = 64

    private func heading(_ key: MediaSortKey) -> some View {
        let active = sort.musicKey == key
        let value = MusicColumnHeading.value(active: active, direction: sort.musicDirection)
        return Button {
            if sort.musicKey == key { sort.musicDirection = sort.musicDirection == .ascending ? .descending : .ascending }
            else { sort.musicKey = key; sort.musicDirection = .ascending }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(key.label).font(.footnote.weight(.semibold))
                if let chevron = MusicColumnHeading.chevron(active: active, direction: sort.musicDirection) {
                    Image(systemName: chevron).font(.caption2.weight(.semibold))
                }
            }
            .foregroundStyle(active ? Color.primary : WharfColor.mutedForeground)
            .lineLimit(1)
            // The whole column width and 44 pt tall, not only the word.
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(key.label))
        .accessibilityValue(value.map { Text($0) } ?? Text(verbatim: ""))
        .accessibilityHint(Text("Changes the sort order."))
        .accessibilityAddTraits(active ? [.isSelected] : [])
    }

    var body: some View {
        HStack(spacing: 12) {
            if selecting { WharfSelectionMark(selected: false).hidden() }
            Color.clear.frame(width: 40, height: 1)
            heading(.title).frame(maxWidth: .infinity, alignment: .leading)
            heading(.artist).containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length * 0.22 }
            heading(.album).containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length * 0.26 }
            Color.clear.frame(width: timeWidth, height: 1)
        }
        .frame(minHeight: 44)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
    }
}
