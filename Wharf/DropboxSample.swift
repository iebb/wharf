import Darwin
import Foundation

/// A closed, versioned dataset. Names/paths are exact dictionary keys, never
/// interpreted as URLs or filesystem paths on the source side. Keep v1 stable.
struct DropboxSample {
    static var enabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["WHARF_DROPBOX_SAMPLE_FIXTURE"] == "1"
        #else
        false
        #endif
    }

    static func permits(_ service: Service) -> Bool { service != .dropboxSample || enabled }
    static var catalogue: [Service] {
        Service.verified + (EmailEngine.enabled ? [.email] : []) + (enabled ? [.dropboxSample] : [])
    }

    static let downloadPrefix = "dropbox-sample-"

    static func connection(name: String, id: UUID = UUID()) -> Connection {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Connection(id: id, name: trimmed.isEmpty ? "Dropbox" : trimmed, service: .dropboxSample,
                          address: "", port: nil, user: "", share: "", startFolder: "", guest: false,
                          usesPrivateKey: false, hostKey: "", fingerprint: "wharf-dropbox-sample-v1")
    }

    static func admits(_ connection: Connection) -> Bool {
        enabled && connection == Self.connection(name: connection.name, id: connection.id)
    }

    static let errorTitle = String(localized: "Couldn’t Open Dropbox Sample")
    static let errorDetail = String(localized: "Try again.")
    static func unavailable() -> EngineFailure {
        EngineFailure(code: "notfound", message: errorTitle, data: nil)
    }

    enum Read: Equatable { case metadata(String, String?), content(String) }
    var didRead: (Read) throws -> Void = { _ in }

    private struct Entry {
        let path: String
        let size: Int64?
        var item: EngineItem {
            EngineItem(name: path.split(separator: "/").last.map(String.init) ?? path, path: path,
                       isDir: size == nil, size: size ?? 0, hasSize: size != nil, modTime: nil)
        }
    }

    // Metadata and payloads deliberately live in separate code paths. Listed
    // sizes are fixture constants, checked against explicit reads in tests.
    private static let readme = "Sample Readme.txt"
    private static let studioNote = "Studio Papers/Project Notes.txt"
    private static let audioNote = "Audio Notes/Session Notes.txt"
    private static let binary = "Sample Data.bin"
    private static let entries: [String: [Entry]] = [
        "": [Entry(path: "Studio Papers", size: nil), Entry(path: "Audio Notes", size: nil),
             Entry(path: readme, size: 37), Entry(path: binary, size: 4)],
        "Studio Papers": [Entry(path: studioNote, size: 26), Entry(path: "Studio Papers/Empty Folder", size: nil)],
        "Studio Papers/Empty Folder": [],
        "Audio Notes": [Entry(path: audioNote, size: 30)]
    ]

    private struct Page {
        let entries: [Entry]
        let next: String?
    }

    private func page(path: String, cursor: String?) throws -> Page {
        try didRead(.metadata(path, cursor))
        guard let entries = Self.entries[path] else { throw Self.unavailable() }
        let continuation = "sample-v1:3E99A1"
        if path.isEmpty {
            if cursor == nil { return Page(entries: Array(entries.prefix(2)), next: continuation) }
            if cursor == continuation { return Page(entries: Array(entries.dropFirst(2)), next: nil) }
        } else if cursor == nil {
            return Page(entries: entries, next: nil)
        }
        throw Self.unavailable()
    }

    func list(path: String) throws -> [EngineItem] {
        guard Self.enabled else { throw Self.unavailable() }
        var result: [EngineItem] = []
        var cursor: String?
        repeat {
            let page = try page(path: path, cursor: cursor)
            result += page.entries.map(\.item)
            cursor = page.next
        } while cursor != nil
        return result
    }

    func containsFile(path: String) -> Bool {
        Self.entries.values.joined().contains { $0.path == path && $0.size != nil }
    }

    static func canPreview(path: String) -> Bool {
        [readme, studioNote, audioNote].contains(path)
    }

    func content(path: String) throws -> Data {
        guard Self.enabled else { throw Self.unavailable() }
        let bytes: Data
        switch path {
        case Self.readme: bytes = Data("These are synthetic Dropbox samples.\n".utf8)
        case Self.studioNote: bytes = Data("Fictional studio project.\n".utf8)
        case Self.audioNote: bytes = Data("Fictional recording session.\n\n".utf8)
        case Self.binary: bytes = Data([0x57, 0x00, 0x48, 0xff])
        default: throw Self.unavailable()
        }
        try didRead(.content(path))
        return bytes
    }
}

extension DownloadDestination {
    /// Install tiny, explicit fixture bytes as a normal local file. The final
    /// publish is atomic; an unconfirmed collision cannot replace an entry.
    static func installDropboxSample(_ bytes: Data, in folder: URL, name: String, replacing expected: DownloadFileIdentity?) throws {
        guard DropboxSample.enabled, isComponent(name) else { throw DropboxSample.unavailable() }
        let target = folder.appending(path: name, directoryHint: .notDirectory)
        let staging = folder.appending(path: ".wharf-sample-\(UUID().uuidString)", directoryHint: .notDirectory)
        try bytes.write(to: staging, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: staging) }
        if let expected, replacementIdentity(named: name, in: folder) != expected {
            throw EngineFailure(code: "exists", message: "", data: nil)
        }
        let status = staging.withUnsafeFileSystemRepresentation { src in
            target.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return EINVAL }
                let result = expected != nil ? Darwin.rename(src, dst) : Darwin.link(src, dst)
                return result == 0 ? 0 : errno
            }
        }
        guard status == 0 else {
            let code: String
            switch status {
            case EEXIST, ENOENT, EISDIR: code = "exists"
            case ENOSPC: code = "low-space"
            case EACCES, EPERM, EROFS: code = "destination-denied"
            default: code = "other"
            }
            throw EngineFailure(code: code, message: "", data: nil)
        }
    }
}
