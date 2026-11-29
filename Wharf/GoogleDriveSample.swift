import Foundation

/// Closed Drive v3-shaped fixture. No URLs, credentials, provider SDK or transport.
struct GoogleDriveSample {
    static var enabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["WHARF_GOOGLE_DRIVE_SAMPLE_FIXTURE"] == "1"
        #else
        false
        #endif
    }

    static let defaultName = String(localized: "Google Drive Sample")
    static let downloadPrefix = "google-drive-sample-"
    static let exportPrefix = downloadPrefix + "pdf-"
    static let listingTitle = String(localized: "Couldn’t Load Files")
    static let pdfMIMEType = "application/pdf"
    static let exportLimit = 10_000_000

    static func connection(name: String = defaultName, id: UUID = UUID()) -> Connection {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Connection(id: id, name: trimmed.isEmpty ? defaultName : trimmed, service: .googleDriveSample,
                          address: "", port: nil, user: "", share: "", startFolder: "", guest: false,
                          usesPrivateKey: false, hostKey: "", fingerprint: "wharf-google-drive-sample-v1")
    }

    static func admits(_ connection: Connection) -> Bool {
        enabled && connection == Self.connection(name: connection.name, id: connection.id)
    }

    static func unavailable() -> EngineFailure { EngineFailure(code: "notfound", message: "", data: nil) }

    enum PDFProblem: Error, Equatable {
        case denied, oversized

        var message: String {
            switch self {
            case .denied: String(localized: "You don’t have permission to get a PDF copy of this Google Doc.")
            case .oversized: String(localized: "The PDF is larger than the 10 MB export limit.")
            }
        }
    }

    static let pdfPreviewFailure = String(localized: "Couldn’t Open PDF Preview")
    static let pdfExportFailure = String(localized: "Couldn’t Export PDF")

    enum Kind: Equatable { case folder, media, document, unsupported }
    struct Metadata {
        let id: String
        let parent: String
        let name: String
        let mimeType: String
        var size: Int64? = nil
        var trashed = false
        var driveID: String? = nil
        var canDownload = true

        var kind: Kind {
            switch mimeType {
            case "application/vnd.google-apps.folder": .folder
            case "application/vnd.google-apps.document": .document
            case "text/plain", GoogleDriveSample.pdfMIMEType: .media
            default: .unsupported
            }
        }
        var visible: Bool { !trashed && driveID == nil && kind != .unsupported }

        func item(in connection: UUID) -> EngineItem {
            EngineItem(name: name, path: "\(connection.uuidString)/\(id)", isDir: kind == .folder,
                       size: size ?? 0, hasSize: size != nil, modTime: nil)
        }
    }

    struct Token: Hashable {
        let connection: UUID
        let directory: String
        let opaque: String
    }

    struct Page {
        let items: [EngineItem]
        let nextPageToken: Token?
    }

    enum PagingError: Error, Equatable { case rejectedToken, invalidSequence }

    /// Keep accepted rows across transient failures and the single allowed
    /// token restart. All attempts, including failed ones, count toward the cap.
    struct Pager {
        static let maxAttempts = 12
        static let maxPages = 6
        static let maxPageRows = 32
        private(set) var items: [EngineItem] = []
        private(set) var finished = false
        private(set) var next: Token?
        private(set) var stopped = false
        private var attempts = 0
        private var pages = 0
        private var restarted = false
        private var seen: Set<Token> = []
        private var ids: Set<String> = []

        mutating func advance(read: (Token?) throws -> Page) throws {
            while !finished {
                try Task.checkCancellation()
                guard !stopped, attempts < Self.maxAttempts, pages < Self.maxPages else {
                    stopped = true
                    throw PagingError.invalidSequence
                }
                attempts += 1
                let page: Page
                do {
                    page = try read(next)
                } catch PagingError.rejectedToken {
                    guard next != nil, !restarted else {
                        stopped = true
                        throw PagingError.invalidSequence
                    }
                    restarted = true
                    next = nil
                    seen.removeAll()
                    continue
                }
                try Task.checkCancellation()
                guard page.items.count <= Self.maxPageRows,
                      page.nextPageToken.map({ !seen.contains($0) }) ?? true else {
                    stopped = true
                    throw PagingError.invalidSequence
                }
                pages += 1
                for item in page.items where ids.insert(item.path).inserted { items.append(item) }
                if let token = page.nextPageToken { seen.insert(token) }
                next = page.nextPageToken
                finished = next == nil
                return
            }
        }
    }

    enum Read: Equatable {
        case list(UUID, String, continuation: Bool)
        case media(UUID, String)
        case export(UUID, String, mimeType: String)
    }
    var didRead: (Read) throws -> Void = { _ in }
    // Fault injection for permission and announced/actual export size. The
    // normal catalogue never needs a large fixture payload.
    var allowsContent: (Metadata) -> Bool = { _ in true }
    var exportSize: (Int) -> Int = { $0 }

    #if DEBUG
    private static let folder = Metadata(id: "gds-7f01", parent: "root", name: "Archive", mimeType: "application/vnd.google-apps.folder")
    private static let first = Metadata(id: "gds-ef20", parent: "root", name: "Route Notes.txt", mimeType: "text/plain", size: 24)
    private static let second = Metadata(id: "gds-b043", parent: folder.id, name: "Route Notes.txt", mimeType: "text/plain", size: 24)
    private static let doc = Metadata(id: "gds-338c", parent: "root", name: "Trail Plan", mimeType: "application/vnd.google-apps.document")
    private static let storedPDF = Metadata(id: "gds-cca4", parent: folder.id, name: "Trail Map.pdf", mimeType: pdfMIMEType, size: 688)
    private static let entries = [folder, first, second, doc, storedPDF,
        Metadata(id: "gds-trash", parent: "root", name: "Discarded", mimeType: "text/plain", trashed: true),
        Metadata(id: "gds-shortcut", parent: "root", name: "Shortcut", mimeType: "application/vnd.google-apps.shortcut"),
        Metadata(id: "gds-shared", parent: "root", name: "Shared", mimeType: "application/vnd.google-apps.folder", driveID: "shared"),
        Metadata(id: "gds-sheet", parent: "root", name: "Sheet", mimeType: "application/vnd.google-apps.spreadsheet")]
    #else
    private static let entries: [Metadata] = []
    #endif

    private static func parent(in connection: Connection, directory: String) -> String? {
        guard admits(connection) else { return nil }
        if directory.isEmpty { return "root" }
        return entries.first { $0.visible && $0.kind == .folder && $0.item(in: connection.id).path == directory }?.id
    }

    static func folderName(in connection: Connection, directory: String) -> String? {
        guard !directory.isEmpty, let id = parent(in: connection, directory: directory) else { return nil }
        return entries.first { $0.id == id }?.name
    }

    static func file(in connection: Connection, directory: String, path: String) -> Metadata? {
        guard let parent = parent(in: connection, directory: directory) else { return nil }
        return entries.first {
            $0.parent == parent && $0.visible && $0.kind != .folder && $0.item(in: connection.id).path == path
        }
    }

    func page(in connection: Connection, directory: String, token: Token?) throws -> Page {
        try Task.checkCancellation()
        guard let parent = Self.parent(in: connection, directory: directory) else { throw Self.unavailable() }
        let continuation = Token(connection: connection.id, directory: directory, opaque: "4c2DfE80n")
        if let token, parent != "root" || token != continuation { throw PagingError.rejectedToken }
        try didRead(.list(connection.id, directory, continuation: token != nil))
        let items = Self.entries.filter { $0.parent == parent && $0.visible }
        if parent == "root", token == nil {
            return Page(items: items.prefix(2).map { $0.item(in: connection.id) }, nextPageToken: continuation)
        }
        return Page(items: (parent == "root" ? items.dropFirst(2) : items[...]).map { $0.item(in: connection.id) }, nextPageToken: nil)
    }

    func media(in connection: Connection, directory: String, path: String) throws -> Data {
        try Task.checkCancellation()
        guard let file = Self.file(in: connection, directory: directory, path: path), file.kind == .media else { throw Self.unavailable() }
        guard file.canDownload, allowsContent(file) else { throw EngineFailure(code: "source-denied", message: "", data: nil) }
        try didRead(.media(connection.id, file.id))
        try Task.checkCancellation()
        #if DEBUG
        switch file.id {
        case Self.first.id: return Data("North trail: blue flag.\n".utf8)
        case Self.second.id: return Data("South trail: green map.\n".utf8)
        case Self.storedPDF.id: return Self.fixtureStoredPDF()
        default: break
        }
        #endif
        throw Self.unavailable()
    }

    func export(in connection: Connection, directory: String, path: String, mimeType: String) throws -> Data {
        try Task.checkCancellation()
        guard mimeType == Self.pdfMIMEType,
              let file = Self.file(in: connection, directory: directory, path: path), file.kind == .document else {
            throw Self.unavailable()
        }
        guard file.canDownload, allowsContent(file) else { throw PDFProblem.denied }
        try didRead(.export(connection.id, file.id, mimeType: mimeType))
        try Task.checkCancellation()
        #if DEBUG
        let bytes = Self.fixturePDF()
        let size = exportSize(bytes.count)
        guard min(size, bytes.count) >= 0, max(size, bytes.count) <= Self.exportLimit else { throw PDFProblem.oversized }
        return bytes
        #else
        throw Self.unavailable()
        #endif
    }

    static func pdfName(_ title: String) -> String {
        var stem = title
        while stem.lowercased().hasSuffix(".pdf") { stem.removeLast(4) }
        return (stem.isEmpty ? "Document" : stem) + ".pdf"
    }

    #if DEBUG
    /// Deterministic single-page output (no timestamps or renderer metadata).
    static func fixturePDF() -> Data {
        makePDF(stream: "BT /F1 25 Tf 60 690 Td (Trail Plan) Tj /F1 14 Tf 0 -38 Td (Synthetic Google Drive sample document.) Tj 0 -24 Td (Meet at the north trail marker.) Tj ET\n")
    }

    static func fixtureStoredPDF() -> Data {
        makePDF(stream: "BT /F1 25 Tf 60 690 Td (Trail Map) Tj /F1 14 Tf 0 -38 Td (This file is stored as a PDF.) Tj 0 -24 Td (The south trail follows the river.) Tj ET\n")
    }

    private static func makePDF(stream: String) -> Data {
        let objects = ["<< /Type /Catalog /Pages 2 0 R >>",
                       "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                       "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 540 760] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
                       "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
                       "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)endstream"]
        var output = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(output.utf8.count)
            output += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = output.utf8.count
        output += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { output += String(format: "%010d 00000 n \n", offset) }
        output += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(output.utf8)
    }
    #endif
}
