import Foundation

struct EngineSpec: Codable, Sendable {
    var kind: String
    var root: String = ""
    var host: String = ""
    var port: String = ""
    var user: String = ""
    var pass: String = ""
    var keyPEM: String = ""
    var keyPass: String = ""
    var hostKey: String = ""
    var share: String = ""
    var guest: Bool = false
    var url: String = ""
    var endpoint: String = ""
    var region: String = ""
    var accessKey: String = ""
    var secretKey: String = ""
    var provider: String = ""
}

struct EngineRequest: Codable, Sendable {
    var op: String
    var spec: EngineSpec?
    var path: String?
    var newPath: String?
    var isDir: Bool?
    var action: String?
    var src: EngineSpec?
    var dst: EngineSpec?
    var srcPath: String?
    var dstPath: String?
    var replace: Bool?
    var id: String?
    var host: String?
    var port: String?
    var trustedHostKey: String?
    var data: String?
    var maxBytes: Int64?
    var expected: FileVersion?
    var createOnly: Bool?
    var cursor: String?
    var search: String?
    var filter: String?
    var limit: Int?
    /// readRange: first byte of the header span; maxBytes bounds its length.
    var offset: Int64?
    /// readRange: if supplied, fail before opening the body if this size changed.
    var expectedSize: Int64?
}

/// The content an editor opened, as measured by the engine.
struct FileVersion: Codable, Hashable, Sendable {
    var size: Int64
    var modTime: String?
    var sha256: String
}

struct EngineItem: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var path: String
    var isDir: Bool
    var size: Int64
    var hasSize: Bool
    var modTime: String?
    var count: Int64?
    var id: String { path }
}

struct EmailEngineItem: Codable, Sendable {
    let id: String
    let name: String
    let sender: String
    let sent: String?
    let mimeType: String
}

struct EngineData: Codable, Sendable {
    var items: [EngineItem]?
    var fingerprint: String?
    var hostKey: String?
    var algorithm: String?
    var id: String?
    var state: String?
    var bytes: Int64?
    var total: Int64?
    var hasTotal: Bool?
    var error: String?
    var code: String?
    var sourcePresent: Bool?
    var destinationExists: Bool?
    var destinationBytes: Int64?
    var newNames: [String]?
    var resumes: Bool?
    var backgroundCompletion: Bool?
    var backends: [String]?
    var rangeServer: Bool?
    var exists: Bool?
    var size: Int64?
    var isDir: Bool?
    var hasSize: Bool?
    var url: String?
    var seekable: Bool?
    var contentType: String?
    var requests: Int64?
    var ranged: Int64?
    var data: String?
    var modTime: String?
    var sha256: String?
    var writable: Bool?
    var method: String?
    var tempName: String?
    var backupName: String?
    var retained: Bool?
    var leftover: String?
    var nextCursor: String?
    var mailboxes: [String]?
    var emailAttachments: [EmailEngineItem]?
}

struct EngineResponse: Codable, Sendable {
    var ok: Bool
    var code: String?
    var error: String?
    var data: EngineData?
}

struct EngineFailure: Error {
    var code: String
    var message: String
    var data: EngineData?
}

enum EngineClient {
    private static let queue = DispatchQueue(label: "ad.neko.wharf.engine")
    /// Thumbnail and track-detail header reads run beside other operations, so
    /// a screenful of them never holds up a listing. MediaLoader bounds how many.
    private static let readQueue = DispatchQueue(label: "ad.neko.wharf.engine.read", attributes: .concurrent)

    #if !WHARF_SHARE_EXTENSION
    // Keep slow mail reads off the file browser/polling lane. Cancellation
    // must not wait behind the operation it is trying to stop.
    private static let emailQueue = DispatchQueue(label: "ad.neko.wharf.email")
    private static let emailControlQueue = DispatchQueue(label: "ad.neko.wharf.email.control")
    #endif

    static func call(_ request: EngineRequest) async throws -> EngineResponse {
        // Mail is an app-only source, not a destination or a generic Go filesystem.
        if request.dst?.kind == "email" || request.spec?.kind == "email" {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        #if !WHARF_SHARE_EXTENSION
        if EmailCopyAdapter.handles(request) {
            return try await EmailCopyAdapter.shared.call(request)
        }
        #endif
        if request.src?.kind == "email" {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        // Save to Wharf never runs Telegram; it hands those sends to the app.
        #if !WHARF_SHARE_EXTENSION
        if TelegramEngineAdapter.handles(request) {
            return try await TelegramEngineAdapter.shared.call(request)
        }
        #endif
        return try await callGo(request)
    }

    static func callGo(_ request: EngineRequest) async throws -> EngineResponse {
        guard !request.op.hasPrefix("email"), request.spec?.kind != "imap", request.src?.kind != "imap", request.dst?.kind != "imap" else {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        return try await run(request, on: request.op == "readRange" ? readQueue : queue)
    }

    #if !WHARF_SHARE_EXTENSION
    static func callEmailGo(_ request: EngineRequest, shouldRun: @escaping @Sendable () -> Bool = { true }) async throws -> EngineResponse {
        guard EmailEngine.enabled else { throw EngineFailure(code: "denied", message: "", data: nil) }
        return try await run(request, on: request.op == "emailCancel" ? emailControlQueue : emailQueue, shouldRun: shouldRun)
    }
    #endif

    private static func run(_ request: EngineRequest, on queue: DispatchQueue, shouldRun: @escaping @Sendable () -> Bool = { true }) async throws -> EngineResponse {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard shouldRun() else { continuation.resume(throwing: CancellationError()); return }
                do {
                    continuation.resume(returning: try callSync(request))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func callSync(_ request: EngineRequest) throws -> EngineResponse {
        let data = try JSONEncoder().encode(request)
        let text = String(decoding: data, as: UTF8.self)
        let response = text.withCString { pointer -> String in
            guard let raw = WharfCall(pointer) else { return "{\"ok\":false,\"code\":\"other\"}" }
            defer { WharfFree(raw) }
            return String(cString: raw)
        }
        let decoded = try JSONDecoder().decode(EngineResponse.self, from: Data(response.utf8))
        if !decoded.ok {
            throw EngineFailure(code: decoded.code ?? "other", message: decoded.error ?? "", data: decoded.data)
        }
        return decoded
    }
}

/// One file opened for playback through the engine's loopback range bridge.
/// The URL holds only 127.0.0.1, a random port, a per-file token and the file
/// name; never a server address or credentials. Don't log it.
struct StreamSession: Sendable {
    let id: String
    let url: URL
    let size: Int64?
    let seekable: Bool

    static func open(spec: EngineSpec, path: String) async throws -> StreamSession {
        let data = try await EngineClient.call(EngineRequest(op: "streamOpen", spec: spec, path: path)).data
        guard let data, let id = data.id, let raw = data.url, let url = URL(string: raw) else {
            throw EngineFailure(code: "other", message: "", data: nil)
        }
        return StreamSession(id: id, url: url, size: data.hasSize == true ? data.size : nil, seekable: data.seekable ?? false)
    }

    /// Bytes fetched from the remote so far, plus the last remote read error.
    func stats() async -> EngineData? {
        try? await EngineClient.call(EngineRequest(op: "streamStats", id: id)).data
    }

    func close() async {
        _ = try? await EngineClient.call(EngineRequest(op: "streamClose", id: id))
    }
}

enum MemoryProbe {
    /// Physical memory footprint in bytes; used by the streaming measurements.
    static func footprint() -> UInt64 { UInt64(WharfMemoryFootprint()) }
}
