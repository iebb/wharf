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

    static func call(_ request: EngineRequest) async throws -> EngineResponse {
        // Save to Wharf never runs Telegram; it hands those sends to the app.
        #if !WHARF_SHARE_EXTENSION
        if TelegramEngineAdapter.handles(request) {
            return try await TelegramEngineAdapter.shared.call(request)
        }
        #endif
        return try await callGo(request)
    }

    static func callGo(_ request: EngineRequest) async throws -> EngineResponse {
        guard request.op != "cacheHTTPSFixtureStart" else { throw EngineFailure(code: "denied", message: "", data: nil) }
        if ["cacheStart", "cacheStatus", "cacheCancel"].contains(request.op) {
            #if DEBUG && !WHARF_SHARE_EXTENSION && targetEnvironment(simulator)
            guard OfflinePlaybackPilot.enabled else { throw EngineFailure(code: "denied", message: "", data: nil) }
            #else
            throw EngineFailure(code: "denied", message: "", data: nil)
            #endif
        }
        return try await withCheckedThrowingContinuation { continuation in
            (request.op == "readRange" ? readQueue : queue).async {
                do {
                    continuation.resume(returning: try callSync(request))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator) && WHARF_OFFLINE_HTTPS_QA && !WHARF_SHARE_EXTENSION
    private struct HTTPSFixtureStart: Encodable, Sendable {
        let op = "cacheHTTPSFixtureStart"
        let id: String
        let origin: String
        let path: String
        let stage: String
        let maxBytes: Int64
        let expected: FileVersion
        let password: String
    }

    static func startHTTPSFixture(id: UUID, origin: String, fixture: OfflinePlaybackPilot.Fixture,
                                  stage: String, maxBytes: Int64, password: String) async throws -> EngineResponse {
        guard let catalog = OfflinePlaybackHTTPSFixture.catalog, catalog.origin == origin, catalog.files.contains(fixture) else {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try callSync(HTTPSFixtureStart(
                        id: id.uuidString, origin: origin, path: fixture.path, stage: stage, maxBytes: maxBytes,
                        expected: FileVersion(size: fixture.bytes, modTime: nil, sha256: fixture.sha256), password: password)))
                } catch {
                    continuation.resume(throwing: EngineFailure(code: (error as? EngineFailure)?.code ?? "other", message: "", data: nil))
                }
            }
        }
    }
    #endif

    private static func callSync(_ request: some Encodable) throws -> EngineResponse {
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
