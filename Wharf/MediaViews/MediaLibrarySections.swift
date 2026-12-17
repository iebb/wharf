import Foundation

/// One snapshot drives both the rows and the explicit queue controls. Search
/// may hide the last play, but must never promote a different song to its place.
struct MediaLibrarySections {
    let history: [MediaHistoryEntry]
    let lastPlayed: MediaHistoryEntry?
    let continuing: [MediaHistoryEntry]
    let recent: [MediaHistoryEntry]

    init(library: MediaLibrary, entries: [MediaHistoryEntry], query: String, playerActive: Bool) {
        let history = entries.filter { $0.kind == library.kind && HistoryFile.kind($0.file) == library.kind }
        self.history = history
        let results = history.filter { entry in
            query.isEmpty || entry.file.name.localizedStandardContains(query)
                || entry.title.localizedStandardContains(query) || entry.artist?.localizedStandardContains(query) == true
        }
        if library == .music {
            let feature = !playerActive && results.first?.id == history.first?.id ? results.first : nil
            lastPlayed = feature
            continuing = []
            recent = results.filter { $0.id != feature?.id }
        } else {
            lastPlayed = nil
            continuing = results.filter { $0.libraryProgress != nil }
            recent = results.filter { $0.libraryProgress == nil }
        }
    }

    var isEmpty: Bool { lastPlayed == nil && continuing.isEmpty && recent.isEmpty }

    /// The cache presenter is gated only by support. Its contents affect the
    /// empty state, never the identity or lifetime of that presenter.
    func showsEmptyState(restoring: Bool, searching: Bool, playerActive: Bool, hasCopies: Bool) -> Bool {
        !restoring && isEmpty && (searching || (!playerActive && !hasCopies))
    }

    var batch: [MediaHistoryEntry]? { Self.canQueue(recent) ? recent : nil }

    /// Do not compact-map a mixed selection into a different queue. This is
    /// only a UI eligibility check; openHistory revalidates identity on tap.
    static func canQueue(_ entries: [MediaHistoryEntry]) -> Bool {
        guard (2...MediaHistoryStore.limit).contains(entries.count) else { return false }
        var ids = Set<UUID>(), paths = Set<Data>()
        return entries.allSatisfy { entry in
            let file = entry.file
            return entry.kind == .music && HistoryFile.kind(file) == .music && entry.version.size > 0
                && ids.insert(entry.id).inserted && paths.insert(Data(file.path.utf8)).inserted
        }
    }

    /// Never expose a path. Use the nearest distinguishing local folder for
    /// collisions, including duplicates hidden by the current search.
    func source(for entry: MediaHistoryEntry, device: String) -> String? {
        let file = entry.file
        let duplicates = history.filter {
            guard $0.id != entry.id else { return false }
            if entry.kind == .videos { return $0.file.name == file.name }
            return $0.title == entry.title && $0.artist == entry.artist
        }
        if entry.kind == .music && duplicates.isEmpty { return nil }
        let components = file.directory.split(separator: "/")
        for (depth, name) in components.reversed().enumerated() {
            if duplicates.allSatisfy({ $0.file.directory.split(separator: "/").dropLast(depth).last != name }) {
                return String(name)
            }
        }
        if entry.kind == .music && duplicates.allSatisfy({ $0.file.name != file.name }) { return file.name }
        return device
    }
}

/// Use the available detail pane, including during split-view resizing. The
/// picture must have enough real pixels in *both* directions to fill 16:9.
struct MediaLibraryLayout {
    let size: CGSize
    var wide: Bool { size.width >= 600 }
    var inset: CGFloat { wide ? 24 : 20 }
    var contentWidth: CGFloat { max(0, size.width - 2 * inset) }
    var sleeve: CGFloat { wide ? 172 : 138 }
    var tile: CGFloat { wide ? 152 : 112 }
    var posterWidth: CGFloat { wide ? contentWidth : size.width }

    func fitsPoster(pixels: CGSize, scale: CGFloat) -> Bool {
        let height = posterWidth * 9 / 16
        guard scale >= 1, posterWidth >= 300, size.height >= height + 260 else { return false }
        return pixels.width >= posterWidth * scale && pixels.height >= height * scale
    }
}
