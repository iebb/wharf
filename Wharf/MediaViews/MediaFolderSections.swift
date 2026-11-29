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
}

enum MediaColor {
    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 100 / 255, green: 169 / 255, blue: 1) : WharfColor.primaryAction
    }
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

    struct AlbumGroup: Identifiable {
        var id: String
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
        var groups: [String: AlbumGroup] = [:]
        for item in items {
            let album = known[item.path]?.album
            let id = album.map { "a:" + $0.lowercased() } ?? "unknown"
            groups[id, default: AlbumGroup(id: id, album: album, tracks: [])].tracks.append(item)
        }
        let ascending = sort.musicKey != .album || sort.musicDirection == .ascending
        var result = groups.values.sorted { a, b in
            compareOptional(a.album, b.album, ascending: ascending) ?? (a.id < b.id)
        }
        for index in result.indices {
            let tracks = result[index].tracks.sorted { a, b in
                trackOrder(known[a.path], known[b.path]) ?? (a.name.localizedStandardCompare(b.name) == .orderedAscending)
            }
            result[index].tracks = tracks
            let artists = Set(tracks.map { known[$0.path]?.albumArtist ?? known[$0.path]?.artist })
            if artists.count == 1, let only = artists.first { result[index].artist = only }
            result[index].year = tracks.lazy.compactMap { known[$0.path]?.year }.first
        }
        return result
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
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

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
    let selecting: Bool
    let isSelected: (EngineItem) -> Bool
    let toggle: (EngineItem) -> Void
    let open: (EngineItem, [EngineItem]) -> Void
    let play: ([EngineItem]) -> Void
    @ViewBuilder let actions: (EngineItem) -> Actions
    @ViewBuilder let otherRow: (EngineItem) -> OtherRow
    @ViewBuilder let options: () -> Options

    @State private var pinchBase: CGFloat = 1
    @State private var visible = VisiblePhotos()
    @State private var lastViewed: String?

    private var media: [EngineItem] { items.filter { MediaKind.of($0) == kind } }
    private var others: [EngineItem] { items.filter { MediaKind.of($0) != kind } }

    var body: some View {
        let media = media
        let _ = store.revision
        Group {
            if media.isEmpty {
                if handPicked && !others.isEmpty { noMatches }
            } else {
                switch kind {
                case .photos: photos(media)
                case .videos: videos(media)
                case .music: music(media)
                }
            }
            otherItems
        }
        .onChange(of: sort.needsAllTags, initial: true) { _, needs in
            // Tag order needs every track's details; read them in the background.
            if needs && kind == .music && !keepsIncomingOrder { store.fill(media, kind: kind) }
        }
        .onChange(of: sort.photoKey, initial: true) { _, key in
            // Month headers need every photo's capture date, not only the ones
            // scrolled into view, or a photo's month depends on what was read.
            if key == .date && kind == .photos && !keepsIncomingOrder { store.fill(media, kind: kind) }
        }
        .onChange(of: galleryName) { _, name in
            if let name { lastViewed = name }
        }
        .onChange(of: viewer.surface) { old, new in
            viewerChanged(from: old, to: new, media: media)
        }
    }

    private var galleryName: String? {
        guard let gallery = viewer.gallery, gallery.files.indices.contains(gallery.index) else { return nil }
        return gallery.files[gallery.index].name
    }

    /// Closing the viewer shows the photo it ended on.
    private func viewerChanged(from old: ViewerCenter.Surface?, to new: ViewerCenter.Surface?, media: [EngineItem]) {
        guard kind == .photos, old == .images, new == nil, let lastViewed else { return }
        guard let item = media.first(where: { $0.name == lastViewed }) else { return }
        let id = photoRowID(for: item, in: media)
        proxy?.scrollTo(id, anchor: .center)
    }

    // MARK: Photos

    private var columns: Int { PhotoDensity.columns(width: max(width, 1), level: sort.photoLevel) }

    private func photoSections(_ media: [EngineItem]) -> [MediaOrdering.PhotoSection] {
        keepsIncomingOrder
            ? (sort.photoKey == .date ? MediaOrdering.photos(media, sort: sort, known: [:]) : [.init(id: "all", title: nil, items: media)])
            : MediaOrdering.photos(media, sort: sort, known: store.known)
    }

    private func chunks(_ items: [EngineItem], size: Int) -> [[EngineItem]] {
        stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
    }

    private func photoRowID(for item: EngineItem, in media: [EngineItem]) -> String {
        for section in photoSections(media) {
            for row in chunks(section.items, size: columns) where row.contains(where: { $0.path == item.path }) {
                return "photos:" + (row.first?.path ?? "")
            }
        }
        return ""
    }

    @ViewBuilder
    private func photos(_ media: [EngineItem]) -> some View {
        let sections = photoSections(media)
        let ordered = sections.flatMap(\.items)
        let columns = columns
        let side = max(1, ((width - PhotoDensity.gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down))
        ForEach(sections) { section in
            Section {
                ForEach(chunks(section.items, size: columns), id: \.first?.path) { row in
                    HStack(spacing: PhotoDensity.gap) {
                        ForEach(row) { item in photoCell(item, side: side, ordered: ordered) }
                    }
                    // A trailing Spacer would add one more gap and push the row off-centre.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: side)
                    .id("photos:" + (row.first?.path ?? ""))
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
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
        .sensoryFeedback(.selection, trigger: sort.photoLevel)
    }

    private func photoCell(_ item: EngineItem, side: CGFloat, ordered: [EngineItem]) -> some View {
        Button {
            if selecting { toggle(item) } else { open(item, ordered) }
        } label: {
            PhotoCell(item: item, slot: store.slot(for: item), side: side, level: sort.photoLevel,
                      selecting: selecting, selected: isSelected(item))
        }
        .buttonStyle(.plain)
        .contextMenu { actions(item) }
        .accessibilityAddTraits(isSelected(item) ? [.isSelected] : [])
        .accessibilityAction(named: Text("Larger Thumbnails")) { setLevel(sort.photoLevel - 1, anchor: nil, ordered: ordered) }
        .accessibilityAction(named: Text("Smaller Thumbnails")) { setLevel(sort.photoLevel + 1, anchor: nil, ordered: ordered) }
        .onAppear { visible.paths.insert(item.path) }
        .onDisappear { visible.paths.remove(item.path) }
        .task(id: item.path) { await store.load(item, kind: .photos) }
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
        if let anchor {
            let id = photoRowID(for: anchor, in: ordered)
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
        ForEach(chunks(media, size: columns), id: \.first?.path) { row in
            HStack(alignment: .top, spacing: gap) {
                ForEach(row) { item in
                    Button {
                        if selecting { toggle(item) } else { open(item, media) }
                    } label: {
                        VideoCell(item: item, slot: store.slot(for: item), width: cell, selecting: selecting, selected: isSelected(item))
                    }
                    .buttonStyle(.plain)
                    .contextMenu { actions(item) }
                    .accessibilityAddTraits(isSelected(item) ? [.isSelected] : [])
                    .task(id: item.path) { await store.load(item, kind: .videos) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 24, trailing: 20))
            .listRowSeparator(.hidden)
        }
    }

    // MARK: Music

    @ViewBuilder
    private func music(_ media: [EngineItem]) -> some View {
        let known = keepsIncomingOrder ? [:] : store.known
        let tracks = keepsIncomingOrder ? media : MediaOrdering.tracks(media, sort: sort, known: known)
        let columns = width >= 700 && !dynamicTypeSize.isAccessibilitySize
        MusicHeader(count: media.count, countKnown: countKnown,
                    playAll: { play(tracks) }, shuffle: { play(tracks.shuffled()) })
            .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 20, trailing: 20))
            .listRowSeparator(.hidden)
        if sort.groupByAlbum && !keepsIncomingOrder {
            let groups = MediaOrdering.albums(media, sort: sort, known: known)
            let order = groups.flatMap(\.tracks)
            ForEach(groups) { group in
                Section {
                    ForEach(group.tracks) { item in trackRow(item, queue: order, albumArtist: group.artist, grouped: true, columns: false) }
                } header: {
                    AlbumHeader(group: group, artworkSlot: group.tracks.lazy.map { store.slot(for: $0) }.first { $0.thumbnail != nil })
                }
            }
        } else {
            if columns { MusicColumnsHeader(sort: $sort) }
            ForEach(tracks) { item in trackRow(item, queue: tracks, albumArtist: nil, grouped: false, columns: columns) }
        }
    }

    private func trackRow(_ item: EngineItem, queue: [EngineItem], albumArtist: String?, grouped: Bool, columns: Bool) -> some View {
        let current = playback.current
        let nowPlaying = current.map { $0.location == location && $0.directory == directory && $0.openPath == (item.path.split(separator: "/").last.map(String.init) ?? item.name) } ?? false
        let active = keepsIncomingOrder && nowPlaying ? playback.musicPresentation(for: FileRef(item, location: location, directory: directory)) : nil
        let artworkID = keepsIncomingOrder ? store.telegramMusicArtworkTaskID(for: item) : nil
        return Button {
            if selecting { toggle(item) } else { open(item, queue) }
        } label: {
            TrackRow(item: item, slot: keepsIncomingOrder ? nil : store.slot(for: item), grouped: grouped, columns: columns, albumArtist: albumArtist,
                     telegram: keepsIncomingOrder, activeMetadata: active.map { EngineAudioMetadata(title: $0.title, artist: $0.artist, duration: $0.duration, artworkKey: nil) },
                     playbackCover: active?.artwork, hasLinkedLyrics: lyricsLinks.hasSidecar(for: item),
                     nowPlaying: nowPlaying, playing: nowPlaying && playback.isPlaying, selecting: selecting, selected: isSelected(item),
                     artworkID: artworkID) { id in
                let image = await store.loadTelegramMusicArtwork(item, id: id)
                if image != nil && !Task.isCancelled {
                    playback.useAvailableMusicCover(for: FileRef(item, location: location, directory: directory))
                }
                return image
            }
        }
        .buttonStyle(.plain)
        .contextMenu { actions(item) }
        .accessibilityAddTraits(isSelected(item) ? [.isSelected] : [])
        .task(id: keepsIncomingOrder ? nil : item.path) {
            guard !keepsIncomingOrder else { return }
            await store.load(item, kind: .music)
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
    }

    // MARK: Other Items and empty match

    @ViewBuilder
    private var otherItems: some View {
        let others = others
        if !others.isEmpty {
            Section {
                ForEach(others) { item in otherRow(item) }
            } header: {
                HStack(alignment: .firstTextBaseline) {
                    Text("Other Items").font(.title3.weight(.semibold)).foregroundStyle(Color.primary)
                    Spacer()
                    Text(others.count == 1 ? LocalizedStringKey("1 item") : "\(others.count) items").font(.subheadline).foregroundStyle(Color.secondary)
                }
                .textCase(nil)
                .padding(.top, media.isEmpty ? 0 : 32)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
        }
    }

    private var noMatches: some View {
        ContentUnavailableView {
            Label(kind == .photos ? LocalizedStringKey("No Photos") : (kind == .videos ? "No Videos" : "No Music"), systemImage: kind.symbol)
        } description: {
            Text("Other items in this folder are below.")
        } actions: {
            Menu { options() } label: { Text("View Options") }
                .buttonStyle(.bordered)
                .tint(MediaColor.accent(colorScheme))
                .frame(minHeight: 44)
        }
        .listRowSeparator(.hidden)
    }
}

// MARK: - Cells

private struct SelectionBadge: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 26))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, MediaColor.accent(colorScheme))
            .background(Circle().stroke(.white, lineWidth: 1.5))
            .accessibilityHidden(true)
    }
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
                        Text(verbatim: item.name).font(.system(size: 11)).foregroundStyle(.secondary)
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
                    Text(verbatim: text).font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundStyle(.white)
                        .padding(.vertical, 3).padding(.horizontal, 6)
                        .background(.black.opacity(0.6), in: .capsule)
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) { if selected { SelectionBadge().padding(5) } }
            Text(verbatim: item.name).font(.subheadline).foregroundStyle(.primary)
                .lineLimit(2).truncationMode(.middle)
            if !detail.isEmpty {
                Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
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
    let count: Int
    let countKnown: Bool
    let playAll: () -> Void
    let shuffle: () -> Void

    var body: some View {
        let accent = MediaColor.accent(colorScheme)
        let buttons = Group {
            Button(action: playAll) {
                Label("Play All", systemImage: "play.fill").font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(.white)
                    // The same fill in Dark Mode: the lighter accent fails contrast under white.
                    .background(WharfColor.primaryAction, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            Button(action: shuffle) {
                Label("Shuffle", systemImage: "shuffle").font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(accent)
                    .background(accent.opacity(colorScheme == .dark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        VStack(alignment: .leading, spacing: 16) {
            if countKnown {
                Text(count == 1 ? LocalizedStringKey("1 track") : "\(count) tracks").font(.subheadline).foregroundStyle(.secondary)
            }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 12) { buttons }
            } else {
                HStack(spacing: 12) { buttons }
            }
        }
    }
}

private struct ArtworkTile: View {
    let slot: MediaSlot?
    var fallback: UIImage? = nil
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        ZStack {
            MediaColor.placeholder
            if let image = slot?.thumbnail ?? fallback {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note").font(.system(size: size * 0.42)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color(.separator), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// Pure display projection: listing data wins, and missing fields do not
/// create placeholder text or separators. Never feeds folder ordering.
struct TelegramTrackPresentation {
    let title: String
    let artist: String?
    let duration: Double?

    init(item: EngineItem, active: EngineAudioMetadata? = nil) {
        func text(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        func validDuration(_ value: Double?) -> Double? {
            guard let value, value.isFinite, value > 0 else { return nil }
            return value
        }
        title = MusicTitle.display(metadata: text(item.audio?.title) ?? text(active?.title), filename: item.name)
        artist = text(item.audio?.artist) ?? text(active?.artist)
        duration = validDuration(item.audio?.duration) ?? validDuration(active?.duration)
    }

    var subtitle: String? {
        let fields = [artist, MediaText.duration(duration)].compactMap { $0 }
        return fields.isEmpty ? nil : fields.joined(separator: " · ")
    }
}

struct TrackRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: EngineItem
    let slot: MediaSlot?
    let grouped: Bool
    let columns: Bool
    let albumArtist: String?
    let telegram: Bool
    let activeMetadata: EngineAudioMetadata?
    let playbackCover: UIImage?
    let hasLinkedLyrics: Bool
    let nowPlaying: Bool
    let playing: Bool
    let selecting: Bool
    let selected: Bool
    let artworkID: TelegramMusicArtworkTaskID?
    let loadArtwork: @MainActor (TelegramMusicArtworkTaskID) async -> UIImage?
    @ScaledMetric(relativeTo: .body) private var artworkSide: CGFloat = 48
    @State private var artworkVisible = false
    @State private var loadedArtwork: (id: TelegramMusicArtworkTaskID, image: UIImage)? = nil

    private var cover: UIImage? {
        if artworkVisible, let loadedArtwork, loadedArtwork.id == artworkID { return loadedArtwork.image }
        return playbackCover
    }

    private var details: MediaDetails? { slot?.details }
    private var presentation: TelegramTrackPresentation { TelegramTrackPresentation(item: item, active: activeMetadata) }
    private var title: String { telegram ? presentation.title : MusicTitle.display(metadata: details?.title, filename: item.name) }
    private var duration: Double? { telegram ? presentation.duration : details?.duration }
    private var artist: String? { telegram ? presentation.artist : details?.artist }
    private var artistTimeInk: Color {
        if telegram && colorScheme == .light && contrast == .standard {
            return Color(red: 99 / 255, green: 99 / 255, blue: 102 / 255)
        }
        return .secondary
    }
    private var subtitle: String? {
        if telegram { return presentation.subtitle }
        let artist = details?.artist
        if grouped { return artist == albumArtist ? nil : artist }
        let parts = [artist, details?.album].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder private var trailing: some View {
        if nowPlaying {
            Group {
                if playing && !reduceMotion {
                    Image(systemName: "waveform").symbolEffect(.variableColor.iterative)
                } else {
                    Image(systemName: playing ? "waveform" : "speaker.wave.2.fill")
                }
            }
            .foregroundStyle(MediaColor.accent(colorScheme))
        } else if (!telegram || columns), let text = MediaText.duration(duration) {
            Text(verbatim: text).font(.subheadline.monospacedDigit()).foregroundStyle(artistTimeInk)
        }
    }

    private var titleText: some View {
        Text(verbatim: title).font(.body)
            .foregroundStyle(nowPlaying ? MediaColor.accent(colorScheme) : Color.primary)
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
                    titleText.fixedSize(horizontal: false, vertical: true)
                    lyricsBadge
                }
            }
        } else {
            titleText.lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
        }
    }

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let visibleArtworkID = artworkVisible ? artworkID : nil
        let tileSide: CGFloat = columns ? 40 : (large ? 56 : artworkSide)
        HStack(alignment: large ? .top : .center, spacing: 12) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? MediaColor.accent(colorScheme) : Color.secondary)
                    .font(.title3).accessibilityHidden(true)
            }
            if grouped {
                Text(verbatim: details?.track.map(String.init) ?? "").font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary).frame(width: 28, alignment: .trailing)
            } else {
                ArtworkTile(slot: slot, fallback: cover, size: tileSide, radius: 6)
            }
            if columns {
                titleWithBadge.frame(maxWidth: .infinity, alignment: .leading)
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                // Leading, as the column headings: the default centres the text in its column.
                Text(verbatim: artist ?? "").font(.subheadline).foregroundStyle(artistTimeInk).lineLimit(1)
                    .containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length * 0.22 }
                Text(verbatim: details?.album ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    .containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length * 0.26 }
                trailing.frame(width: 64, alignment: .trailing)
            } else if large {
                VStack(alignment: .leading, spacing: 4) {
                    titleWithBadge
                    if let subtitle { Text(verbatim: subtitle).font(.footnote).foregroundStyle(artistTimeInk) }
                    trailing
                }
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                Spacer(minLength: 0)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    titleWithBadge
                    if let subtitle { Text(verbatim: subtitle).font(.footnote).foregroundStyle(artistTimeInk).lineLimit(1) }
                }
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                Spacer(minLength: 8)
                trailing
            }
        }
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .contentShape(Rectangle())
        // Observe the full, concrete row label, not a conditional List child or the artwork tile.
        .onScrollVisibilityChange(threshold: 0.01) { isVisible in
            // Remember visibility even if this Telegram item gets its artwork ID later.
            guard telegram else { return }
            artworkVisible = isVisible
            if !isVisible { loadedArtwork = nil }
        }
        .onDisappear {
            artworkVisible = false
            loadedArtwork = nil
        }
        .task(id: visibleArtworkID) {
            guard let id = visibleArtworkID, artworkVisible, !Task.isCancelled,
                  let image = await loadArtwork(id), !Task.isCancelled, artworkVisible else { return }
            loadedArtwork = (id, image)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [title, hasLinkedLyrics ? String(localized: "Linked lyrics") : nil, artist, details?.album, MediaText.spokenDuration(duration)].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityValue(nowPlaying ? Text("Now Playing") : Text(verbatim: ""))
    }
}

private struct AlbumHeader: View {
    let group: MediaOrdering.AlbumGroup
    let artworkSlot: MediaSlot?

    var body: some View {
        HStack(spacing: 12) {
            ArtworkTile(slot: artworkSlot, size: 64, radius: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: group.album ?? String(localized: "Unknown Album")).font(.headline).foregroundStyle(Color.primary)
                let artist = [group.artist, group.year.map(String.init)].compactMap { $0 }.joined(separator: " · ")
                if !artist.isEmpty { Text(verbatim: artist).font(.subheadline).foregroundStyle(Color.secondary) }
            }
            Spacer(minLength: 0)
        }
        .textCase(nil)
        .padding(.top, 24).padding(.bottom, 12)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// iPad column headings for the Music list; tapping one sorts by it.
private struct MusicColumnsHeader: View {
    @Binding var sort: MediaSortState

    private func heading(_ key: MediaSortKey) -> some View {
        Button {
            if sort.musicKey == key { sort.musicDirection = sort.musicDirection == .ascending ? .descending : .ascending }
            else { sort.musicKey = key; sort.musicDirection = .ascending }
        } label: {
            Text(key.label).font(.footnote.weight(.semibold)).foregroundStyle(sort.musicKey == key ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(sort.musicKey == key ? [.isSelected] : [])
    }

    var body: some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: 40, height: 1)
            heading(.title).frame(maxWidth: .infinity, alignment: .leading)
            heading(.artist).containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length * 0.22 }
            heading(.album).containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length * 0.26 }
            Color.clear.frame(width: 64, height: 1)
        }
        .frame(minHeight: 32)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
    }
}
