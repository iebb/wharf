import Foundation
import SwiftUI

/// The three file kinds that have their own folder view.
enum MediaKind: String, Codable, Sendable, CaseIterable {
    case photos, videos, music

    /// Images (HEIC and RAW included) the image viewer opens, videos and audio.
    static func of(_ item: EngineItem) -> MediaKind? {
        guard !item.isDir else { return nil }
        switch ViewerRouter.route(for: item.name) {
        case .image: return .photos
        case .video: return .videos
        case .audio: return .music
        default: return nil
        }
    }

    var symbol: String {
        switch self {
        case .photos: "photo.on.rectangle"
        case .videos: "film"
        case .music: "music.note.list"
        }
    }
}

/// What the View Options menu offers. Automatic is never stored.
enum FolderViewChoice: String, CaseIterable, Identifiable, Sendable {
    case automatic, list, grid, photos, videos, music
    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .automatic: "Automatic"
        case .list: "List"
        case .grid: "Grid"
        case .photos: "Photos"
        case .videos: "Videos"
        case .music: "Music"
        }
    }

    var symbol: String {
        switch self {
        case .automatic: "wand.and.stars"
        case .list: "list.bullet"
        case .grid: "square.grid.2x2"
        case .photos: MediaKind.photos.symbol
        case .videos: MediaKind.videos.symbol
        case .music: MediaKind.music.symbol
        }
    }
}

/// The layout a folder is drawn with once its view has been decided.
enum FolderPresentation: Equatable, Sendable {
    case list, grid, media(MediaKind)

    init(_ choice: FolderViewChoice, fallback: BrowserLayout) {
        switch choice {
        case .automatic: self = fallback == .grid ? .grid : .list
        case .list: self = .list
        case .grid: self = .grid
        case .photos: self = .media(.photos)
        case .videos: self = .media(.videos)
        case .music: self = .media(.music)
        }
    }

    var choice: FolderViewChoice {
        switch self {
        case .list: .list
        case .grid: .grid
        case .media(.photos): .photos
        case .media(.videos): .videos
        case .media(.music): .music
        }
    }

    var mediaKind: MediaKind? { if case .media(let kind) = self { kind } else { nil } }
}

enum MediaClassifier {
    /// At least 70% of the files, and at least 4 files, are one kind. Folders
    /// don't count either way.
    static let minimumFiles = 4

    static func automaticKind(_ items: [EngineItem]) -> MediaKind? {
        var files = 0
        var counts: [MediaKind: Int] = [:]
        for item in items where !item.isDir {
            files += 1
            if let kind = MediaKind.of(item) { counts[kind, default: 0] += 1 }
        }
        guard files >= minimumFiles else { return nil }
        for kind in MediaKind.allCases {
            if let count = counts[kind], count * 10 >= files * 7 { return kind }
        }
        return nil
    }

    /// The view for a folder whose first page has listed.
    static func presentation(choice: FolderViewChoice, items: [EngineItem], fallback: BrowserLayout) -> FolderPresentation {
        if choice == .automatic, let kind = automaticKind(items) { return .media(kind) }
        return FolderPresentation(choice, fallback: fallback)
    }
}

/// Per-folder view choice and thumbnail size, on this device only, keyed by
/// location (connection) and path. Choosing Automatic deletes the choice.
struct FolderViewStore {
    var defaults: UserDefaults = .standard

    static func folderKey(_ location: LocationRef, path: String) -> String {
        let owner: String
        switch location {
        case .local: owner = "local"
        case .connection(let id): owner = "connection:" + id.uuidString
        case .folder(let id): owner = "folder:" + id.uuidString
        }
        return owner + "|" + path
    }

    private func choiceKey(_ location: LocationRef, _ path: String) -> String { "folderView.choice." + Self.folderKey(location, path: path) }
    private func levelKey(_ location: LocationRef, _ path: String) -> String { "folderView.photoLevel." + Self.folderKey(location, path: path) }

    func choice(_ location: LocationRef, path: String) -> FolderViewChoice {
        defaults.string(forKey: choiceKey(location, path)).flatMap(FolderViewChoice.init(rawValue:)) ?? .automatic
    }

    func setChoice(_ choice: FolderViewChoice, _ location: LocationRef, path: String) {
        if choice == .automatic { defaults.removeObject(forKey: choiceKey(location, path)) }
        else { defaults.set(choice.rawValue, forKey: choiceKey(location, path)) }
    }

    func photoLevel(_ location: LocationRef, path: String) -> Int {
        let stored = defaults.object(forKey: levelKey(location, path)) as? Int
        return PhotoDensity.clamp(stored ?? PhotoDensity.defaultLevel)
    }

    func setPhotoLevel(_ level: Int, _ location: LocationRef, path: String) {
        defaults.set(PhotoDensity.clamp(level), forKey: levelKey(location, path))
    }
}

/// Photos grid densities by target cell width (design §4), largest first.
enum PhotoDensity {
    static let targets: [CGFloat] = [130, 97, 77, 55]
    static let defaultLevel = 1
    static let gap: CGFloat = 2

    static func clamp(_ level: Int) -> Int { min(max(level, 0), targets.count - 1) }

    static func columns(width: CGFloat, level: Int) -> Int {
        let target = targets[clamp(level)]
        // Nearest, not floor: at 393 pt this gives the 3 / 4 / 5 / 7 the design
        // asks for (floor would give 2 columns at the 130 pt level).
        return max(1, Int(((width + gap) / (target + gap)).rounded()))
    }
}

/// Sort options per view (copy: Sort By, per-view changes).
enum MediaSortKey: String, CaseIterable, Identifiable, Sendable {
    case date, name, dateModified, size, kind, fileName, title, artist, album
    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .date: "Date"
        case .name: "Name"
        case .dateModified: "Date Modified"
        case .size: "Size"
        case .kind: "Kind"
        case .fileName: "File Name"
        case .title: "Title"
        case .artist: "Artist"
        case .album: "Album"
        }
    }

    static func options(for kind: MediaKind) -> [MediaSortKey] {
        switch kind {
        case .photos: [.date, .name, .dateModified, .size, .kind]
        case .videos: [.name, .dateModified, .size, .kind]
        case .music: [.fileName, .title, .artist, .album]
        }
    }

    static func defaults(for kind: MediaKind) -> (MediaSortKey, SortDirection) {
        switch kind {
        case .photos: (.date, .descending)
        case .videos: (.name, .ascending)
        case .music: (.fileName, .ascending)
        }
    }

    /// Today's list sort for the keys both share.
    var fileSortKey: SortKey? {
        switch self {
        case .name, .fileName: .name
        case .dateModified: .date
        case .size: .size
        case .kind: .kind
        default: nil
        }
    }
}
