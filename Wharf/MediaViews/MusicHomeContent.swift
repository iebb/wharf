import SwiftUI

enum MusicHomeLayout: String, CaseIterable {
    case trackList, recordShelf
    static let key = "musicHomeLayout"

    init(saved: String?) {
        self = saved.flatMap(Self.init(rawValue:)) ?? .trackList
    }

    var label: LocalizedStringKey { self == .trackList ? "Track list" : "Record shelf" }
    var symbol: String { self == .trackList ? "list.bullet" : "square.grid.2x2" }

    /// A temporary reading accommodation is never a preference change.
    func usesShelf(width: CGFloat, single: Bool, accessibility: Bool, minimumTitle: CGFloat) -> Bool {
        let available = single ? min(246, width - 40) : (width - 55) / 2
        return self == .recordShelf && !accessibility && available >= minimumTitle + 44
    }
}

/// A read-only projection. Only the original history entry or the exact
/// authorized cache ID goes back to the existing playback/removal paths.
struct MusicHomeSong: Identifiable {
    let id: UUID
    let title: String
    let artist: String?
    let seconds: Double?
    let distinction: String?
    let history: MediaHistoryEntry?
    let thumbnail: Data?

    init(history entry: MediaHistoryEntry, source: String?) {
        history = entry
        id = entry.id
        let name = entry.file.name
        title = MusicTitle.display(metadata: entry.title == name ? nil : AudioTags.cleaned(entry.title), filename: name)
        artist = AudioTags.cleaned(entry.artist)
        seconds = entry.duration
        distinction = source
        thumbnail = nil
    }

    init(cached track: CachedMusicTrack) {
        history = nil
        id = track.id
        title = track.title
        artist = track.artist
        seconds = track.seconds
        distinction = track.distinction
        thumbnail = track.thumbnail
    }

    var spokenDetail: String {
        [artist, distinction, MediaText.spokenDuration(seconds)].compactMap { $0 }.joined(separator: ", ")
    }
}

struct MusicHomeContent {
    enum Scope { case loading, empty, history, noResults, cache, playlists, unavailable }
    let scope: Scope
    let songs: [MusicHomeSong]
    let playlists: [LocalPlaylist]
    let batch: [MediaHistoryEntry]?
    let cacheFailed: Bool
    let playlistsFailed: Bool
    let hasHistory: Bool
    let hasSinglePlay: Bool

    // Filter before choosing the fallback or distinguishing duplicate titles.
    // Only a deliberate visit to Cached Music should reveal automatic copies.
    @MainActor static func cachedEntries(in model: AppModel) -> [OfflinePlaybackEntry] {
        model.cachedMusicEntries.filter { !$0.isAutomaticTelegram }
    }

    @MainActor init(model: AppModel, query: String) {
        let history = model.mediaHistory
        // Both layouts have a single section with no separately featured
        // song. Use the library's un-split presentation for the entire batch.
        let sections = MediaLibrarySections(library: .music, entries: history.entries, query: query, playerActive: true)
        let hasHistory = !sections.history.isEmpty
        self.hasHistory = hasHistory
        hasSinglePlay = sections.history.count == 1
        batch = sections.batch
        let local = model.localPlaylists
        playlistsFailed = local.loadFailed
        let cacheSupported = PlayedMusicPolicy.manualAvailable
        let failed = cacheSupported && model.offlinePlayback.loadFailed
        let cached = cacheSupported && !failed && !hasHistory ? Self.cachedEntries(in: model) : []
        cacheFailed = failed || (cacheSupported && (model.musicOwnerRestoreDeferred ||
            !model.musicOwners.unavailable.isDisjoint(with: model.connections.map(\.id))))
        if hasHistory {
            scope = sections.recent.isEmpty ? .noResults : .history
            let device = model.deviceName
            songs = sections.recent.map { MusicHomeSong(history: $0, source: sections.source(for: $0, device: device)) }
            playlists = []
        } else if history.isRestoring {
            scope = .loading
            songs = []
            playlists = []
        } else if !cached.isEmpty {
            scope = .cache
            songs = CachedMusicTrack.rows(from: cached).map(MusicHomeSong.init(cached:))
            playlists = []
        } else {
            songs = []
            playlists = local.loadFailed ? [] : local.playlists
            if !playlists.isEmpty { scope = .playlists }
            else if local.isRestoring { scope = .loading }
            else if playlistsFailed || cacheFailed { scope = .unavailable }
            else { scope = .empty }
        }
    }

    func anchor(visible: [UUID], atTop: Bool) -> UUID? {
        guard !atTop else { return nil }
        return songs.first(where: { visible.contains($0.id) })?.id
    }
}
