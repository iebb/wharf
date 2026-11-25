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
    var data: String?
    var modTime: String?
    var sha256: String?
    var writable: Bool?
    var method: String?
    var tempName: String?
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

    static func call(_ request: EngineRequest) async throws -> EngineResponse {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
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
