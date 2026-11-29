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

/// Failure after the local publish point: the picker must not offer a retry.
enum DropboxSampleDownloadIssue: Error, Equatable {
    case unconfirmed(String)
    case historyUnavailable(String)

    var title: String {
        switch self {
        case .unconfirmed: String(localized: "Couldn’t Confirm Download")
        case .historyUnavailable: String(localized: "Download History Not Saved")
        }
    }

    var message: String {
        switch self {
        case .unconfirmed(let path):
            String(localized: "Wharf couldn’t confirm the saved file. Check “\(path)” before downloading again.")
        case .historyUnavailable(let path):
            String(localized: "Wharf saved the file at “\(path)” but couldn’t record it in Transfers. You don’t need to download it again.")
        }
    }
}

extension DownloadDestination {
    /// Atomically add a new name only. After link succeeds, a missing/mismatched
    /// target is unconfirmed, not a start failure. Hold the staged inode open
    /// through verification so an unrelated replacement cannot reuse its inode.
    static func installDropboxSample(_ bytes: Data, in folder: URL, name: String) throws -> DownloadFileIdentity? {
        guard DropboxSample.enabled else { throw DropboxSample.unavailable() }
        return try installSample(bytes, in: folder, name: name)
    }

    static func installOneDriveSample(_ bytes: Data, in folder: URL, name: String) throws -> DownloadFileIdentity? {
        guard OneDriveSample.enabled else { throw OneDriveSample.unavailable() }
        return try installSample(bytes, in: folder, name: name)
    }

    static func installGoogleDriveSample(_ bytes: Data, in folder: URL, name: String) throws -> DownloadFileIdentity? {
        guard GoogleDriveSample.enabled else { throw GoogleDriveSample.unavailable() }
        return try installSample(bytes, in: folder, name: name)
    }

    private static func installSample(_ bytes: Data, in folder: URL, name: String) throws -> DownloadFileIdentity? {
        guard isComponent(name) else { throw DropboxSample.unavailable() }
        let target = folder.appending(path: name, directoryHint: .notDirectory)
        let staging = folder.appending(path: ".wharf-sample-\(UUID().uuidString)", directoryHint: .notDirectory)
        try bytes.write(to: staging, options: .withoutOverwriting)
        var removedStaging = false
        defer { if !removedStaging { try? FileManager.default.removeItem(at: staging) } }
        let descriptor: Int32 = staging.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw DropboxSample.unavailable() }
        defer { _ = Darwin.close(descriptor) }
        let size = Int64(bytes.count)
        var staged = stat()
        guard Darwin.fstat(descriptor, &staged) == 0, (staged.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), staged.st_size == size else {
            throw DropboxSample.unavailable()
        }
        try Task.checkCancellation()
        let status = staging.withUnsafeFileSystemRepresentation { src in
            target.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return EINVAL }
                return Darwin.link(src, dst) == 0 ? 0 : errno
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
        // Unlink before reading the final signature: link count changes ctime.
        do { try FileManager.default.removeItem(at: staging); removedStaging = true }
        catch { return nil }
        return installedSampleIdentity(at: target, stagedDevice: staged.st_dev, stagedInode: staged.st_ino, size: size)
    }
}
