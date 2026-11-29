import Foundation

/// Closed, in-process fixture. Neither synthetic origin is a network client.
struct OneDriveSample {
    static var enabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["WHARF_ONEDRIVE_SAMPLE_FIXTURE"] == "1"
        #else
        false
        #endif
    }

    static let downloadPrefix = "onedrive-sample-"
    static let defaultName = "OneDrive"
    static func connection(name: String = defaultName, id: UUID = UUID()) -> Connection {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Connection(id: id, name: trimmed.isEmpty ? defaultName : trimmed, service: .oneDriveSample,
                   address: "", port: nil, user: "", share: "", startFolder: "", guest: false,
                   usesPrivateKey: false, hostKey: "", fingerprint: "wharf-onedrive-sample-v1")
    }

    static func admits(_ connection: Connection) -> Bool {
        enabled && connection == Self.connection(name: connection.name, id: connection.id)
    }

    static func unavailable() -> EngineFailure {
        EngineFailure(code: "notfound", message: "", data: nil)
    }
    static let listingTitle = String(localized: "Couldn’t Load Files")
    static func openTitle(_ name: String) -> String { String(localized: "Couldn’t Open ‘\(name)’") }

    // Fault hooks contain no links, so even test diagnostics cannot disclose a grant.
    enum Read: Equatable { case children(String, continuation: Bool), contentRedirect(String), contentBytes(String) }
    var didRead: (Read) throws -> Void = { _ in }
    var now: () -> Date = { Date() }

    struct DriveItem: Encodable {
        struct ParentReference: Encodable { let driveId: String; let id: String }
        struct Folder: Encodable { let childCount: Int }
        struct File: Encodable { let mimeType: String }
        let id: String
        let name: String
        let parentReference: ParentReference
        let size: Int64
        let folder: Folder?
        let file: File?

        var path: String { "\(parentReference.driveId)/\(id)" }
        var item: EngineItem {
            EngineItem(name: name, path: path, isDir: folder != nil, size: size,
                       hasSize: file != nil, modTime: nil)
        }
    }

    struct Children: Encodable {
        let value: [DriveItem]
        let nextLink: URL?
        enum CodingKeys: String, CodingKey { case value; case nextLink = "@odata.nextLink" }

        func merging(into previous: [EngineItem]) -> [EngineItem] {
            var ids = Set(previous.map(\.path))
            return previous + value.compactMap { ids.insert($0.path).inserted ? $0.item : nil }
        }
    }

    #if DEBUG
    private static let driveID = "wharf-fixture-drive-v1"
    private static let rootID = "root"
    private static let rootPath = "\(driveID)/\(rootID)"
    private static let graphHost = "graph.onedrive-fixture.invalid"
    private static let next = URL(string: "https://\(graphHost)/v1.0/drives/\(driveID)/items/\(rootID)/children?$skiptoken=8AC53EF1")!

    private static func folder(_ id: String, _ name: String) -> DriveItem {
        DriveItem(id: id, name: name, parentReference: .init(driveId: driveID, id: rootID), size: 0,
                  folder: .init(childCount: 1), file: nil)
    }
    private static func file(_ id: String, _ name: String, _ parent: String, size: Int64) -> DriveItem {
        DriveItem(id: id, name: name, parentReference: .init(driveId: driveID, id: parent), size: size,
                  folder: nil, file: .init(mimeType: "text/plain"))
    }

    // Fixture metadata is independent of the content origin and never reads bytes.
    private static let folders = [folder("field", "Field Notes"), folder("archive", "Archive")]
    private static let rootFile = file("intro", "Start Here.txt", rootID, size: 38)
    private static let notes = [file("archive-note", "Route Notes.txt", "archive", size: 24),
                                file("field-note", "Route Notes.txt", "field", size: 23)]
    private static let files = [rootFile] + notes

    /// GET /drives/{drive-id}/items/{id}/children. The continuation is accepted
    /// only verbatim for this origin, drive and parent; never parsed/rebuilt.
    func children(path: String, nextLink: URL?) throws -> Children {
        guard Self.enabled else { throw Self.unavailable() }
        let parent = path.isEmpty ? Self.rootPath : path
        try Task.checkCancellation()
        if let nextLink {
            guard parent == Self.rootPath, nextLink.absoluteString == Self.next.absoluteString else { throw Self.unavailable() }
            try didRead(.children(parent, continuation: true))
            return Children(value: [Self.rootFile], nextLink: nil)
        }
        try didRead(.children(parent, continuation: false))
        if parent == Self.rootPath {
            return Children(value: Self.folders, nextLink: Self.next)
        }
        guard let folder = Self.folders.first(where: { $0.path == parent }) else { throw Self.unavailable() }
        return Children(value: Self.notes.filter { $0.parentReference.id == folder.id }, nextLink: nil)
    }

    static func folderName(path: String) -> String? {
        guard enabled else { return nil }
        return folders.first { $0.path == path }?.name
    }
    static func containsFile(path: String, in directory: String, name: String) -> Bool {
        enabled && files.contains { $0.path == path && $0.name == name && "\(driveID)/\($0.parentReference.id)" == (directory.isEmpty ? rootPath : directory) }
    }
    static func canPreview(path: String) -> Bool {
        enabled && files.contains { $0.path == path && $0.file?.mimeType == "text/plain" }
    }

    private struct Redirect {
        let status = 302
        let location: URL
    }

    /// GET /drives/{drive-id}/items/{id}/content, not a bytes response.
    private func redirect(path: String, origin: inout ContentOrigin) throws -> Redirect {
        guard Self.enabled, let file = Self.files.first(where: { $0.path == path }) else { throw Self.unavailable() }
        try didRead(.contentRedirect(path))
        return Redirect(location: origin.issue(itemID: file.id, now: now()))
    }

    private struct ContentOrigin {
        static let host = "content.onedrive-fixture.invalid"
        private var grant: (url: URL, itemID: String, expires: Date)?

        mutating func issue(itemID: String, now: Date) -> URL {
            let url = URL(string: "https://\(Self.host)/download/\(UUID().uuidString)")!
            grant = (url, itemID, now.addingTimeInterval(30))
            return url
        }

        // The content GET receives only the opaque URL, not graph metadata or
        // credentials. This per-attempt origin has no global store or logging.
        func fetch(url: URL, now: Date) throws -> Data {
            guard let grant, url.absoluteString == grant.url.absoluteString, now < grant.expires else {
                throw OneDriveSample.unavailable()
            }
            switch grant.itemID {
            case "intro": return Data("Synthetic OneDrive sample files only.\n".utf8)
            case "archive-note": return Data("Archive: keep this map.\n".utf8)
            case "field-note": return Data("Field: mark the trail.\n".utf8)
            default: throw OneDriveSample.unavailable()
            }
        }
    }

    func content(path: String) throws -> Data {
        try Task.checkCancellation()
        // Each explicit attempt creates a new grant; never cache or retry it.
        do {
            var origin = ContentOrigin()
            let response = try redirect(path: path, origin: &origin)
            guard response.status == 302 else { throw Self.unavailable() }
            try didRead(.contentBytes(path))
            try Task.checkCancellation()
            return try origin.fetch(url: response.location, now: now())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw EngineFailure(code: "sample-content", message: "", data: nil)
        }
    }
    #else
    func children(path: String, nextLink: URL?) throws -> Children { throw Self.unavailable() }
    static func folderName(path: String) -> String? { nil }
    static func containsFile(path: String, in directory: String, name: String) -> Bool { false }
    static func canPreview(path: String) -> Bool { false }
    func content(path: String) throws -> Data { throw Self.unavailable() }
    #endif

    func list(path: String) throws -> [EngineItem] {
        let first = try children(path: path, nextLink: nil)
        guard let next = first.nextLink else { return first.merging(into: []) }
        let last = try children(path: path, nextLink: next)
        guard last.nextLink == nil else { throw Self.unavailable() }
        return last.merging(into: first.merging(into: []))
    }
}
