import AVFoundation
import Foundation
@preconcurrency import Network
import Security
import WharfTelegram

/// A single inclusive HTTP byte range. Deliberately rejects multipart ranges.
struct TelegramHTTPRange: Equatable, Sendable {
    let start: Int64
    let end: Int64
    var length: Int64 { end - start + 1 }

    static func parse(_ header: String?, size: Int64) throws -> TelegramHTTPRange? {
        guard let header, !header.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let value = header.trimmingCharacters(in: .whitespaces)
        guard size > 0, value.hasPrefix("bytes="), !value.contains(",") else { throw InvalidRange() }
        let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw InvalidRange() }
        func number(_ text: Substring) -> Int64? {
            let digits = text.trimmingCharacters(in: .whitespaces)
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(digits)
        }
        if parts[0].trimmingCharacters(in: .whitespaces).isEmpty {
            guard let suffix = number(parts[1]), suffix > 0 else { throw InvalidRange() }
            return TelegramHTTPRange(start: max(0, size - suffix), end: size - 1)
        }
        guard let start = number(parts[0]), start < size else { throw InvalidRange() }
        let end: Int64
        if parts[1].trimmingCharacters(in: .whitespaces).isEmpty { end = size - 1 }
        else {
            guard let last = number(parts[1]), last >= start else { throw InvalidRange() }
            end = min(last, size - 1)
        }
        return TelegramHTTPRange(start: start, end: end)
    }
    struct InvalidRange: Error {}
}

/// A single-use view of the contiguous beginning AVPlayer already requested.
/// No file, URL or range source is available to this parser. Never fill gaps,
/// keep a whole recording, or retain bytes after playback takes its snapshot.
struct TelegramMusicHeader: Sendable {
    private let limit: Int
    private var bytes: [UInt8] = []

    init(size: Int64) {
        limit = min(MediaLimits.audioWindow, Int(max(1, size) - 1))
    }

    mutating func observe(_ data: Data, offset: Int64) {
        let count = bytes.count
        guard count < limit, offset >= 0, offset <= Int64(count) else { return }
        bytes.append(contentsOf: data.dropFirst(count - Int(offset)).prefix(limit - count))
    }

    @concurrent func tags() async -> AudioTags {
        guard !Task.isCancelled, !bytes.isEmpty else { return AudioTags() }
        let start = ID3Reader.tagSize(bytes) ?? 0
        let id3 = start > 0 ? ID3Reader.parse(bytes) : AudioTags()
        let view = ByteView(bytes)
        if ISOBoxes.isISOBMFF(view), let moov = ISOBoxes.children(view, from: 0, to: bytes.count).first(where: { $0.type == "moov" }) {
            return MP4TagReader.parseMoov(Array(bytes[moov.start..<ISOBoxes.end(moov, within: bytes.count)]))
        }
        if FLACReader.isFLAC(view, at: start) {
            return FLACReader.parse(bytes, start: start).tags.merged(with: id3)
        }
        return id3
    }
}

/// One ephemeral IPv4 loopback listener per stream. A send must drain before
/// another bounded Telegram read starts; no media is prefetched on open/HEAD.
actor TelegramRangeServer {
    static let chunkSize = 512 * 1024
    /// Telegram returned less than asked. The file exists; the read failed.
    static let incompleteRead = TelegramError.telegram("FILE_READ_INCOMPLETE")
    let id: String
    private let token: String
    private let service: TelegramService
    private let item: TelegramMediaItem
    private let expectedAccountID: Int64?
    private let openedAudio: EngineAudioMetadata?
    private var musicHeader: TelegramMusicHeader?
    private let queue = DispatchQueue(label: "ad.neko.wharf.telegram.range")
    private var listener: NWListener?
    private var startup: CheckedContinuation<UInt16, Error>?
    private var clients: [UUID: (NWConnection, Task<Void, Never>)] = [:]
    private var closed = false
    private var bytes: Int64 = 0
    private var requests: Int64 = 0
    private var ranged: Int64 = 0
    private var lastFailure: EngineFailure?

    init(service: TelegramService, item: TelegramMediaItem, expectedAccountID: Int64? = nil, openedAudio: EngineAudioMetadata? = nil) throws {
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            throw EngineFailure(code: "other", message: "Couldn't start playback.", data: nil)
        }
        token = Data(random).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        id = "telegram-stream-" + UUID().uuidString
        self.service = service
        self.item = item
        self.expectedAccountID = expectedAccountID
        self.openedAudio = openedAudio
        if openedAudio != nil { musicHeader = TelegramMusicHeader(size: item.size) }
    }

    func takeMusicHeader(matching audio: EngineAudioMetadata) -> TelegramMusicHeader? {
        guard !closed, openedAudio == audio, openedAudio?.binding?.isCurrent() == true else { return nil }
        defer { musicHeader = nil }
        return musicHeader
    }

    func open() async throws -> EngineData {
        guard !closed, listener == nil, item.size > 0 else { throw CancellationError() }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        server.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        server.stateUpdateHandler = { [weak self] state in
            Task { await self?.listenerChanged(state) }
        }
        let port = try await withCheckedThrowingContinuation { continuation in
            startup = continuation
            server.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) { [weak self] in Task { await self?.startupTimedOut() } }
        }
        // The filename is cosmetic; it contains no peer ID, root or account.
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/\(token)/\(URL(fileURLWithPath: item.fileName).lastPathComponent)"
        guard let url = components.url else { throw URLError(.badURL) }
        return EngineData(id: id, size: item.size, hasSize: true, url: url.absoluteString,
                          seekable: item.size > 0, contentType: safeContentType, openedAudio: openedAudio)
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let port = listener?.port?.rawValue { startup?.resume(returning: port); startup = nil }
        case .failed(let error):
            startup?.resume(throwing: error); startup = nil
            close()
        case .cancelled:
            startup?.resume(throwing: CancellationError()); startup = nil
        default: break
        }
    }

    private func startupTimedOut() {
        guard startup != nil else { return }
        startup?.resume(throwing: URLError(.timedOut)); startup = nil
        close()
    }

    func stats() -> EngineData {
        EngineData(id: id, bytes: bytes, error: lastFailure?.message, code: lastFailure?.code,
                   size: item.size, hasSize: true, requests: requests, ranged: ranged)
    }

    func close() {
        closed = true
        musicHeader = nil
        startup?.resume(throwing: CancellationError()); startup = nil
        listener?.cancel(); listener = nil
        for (connection, task) in clients.values { task.cancel(); connection.cancel() }
        clients.removeAll()
    }

    private var safeContentType: String {
        Self.contentType(fileName: item.fileName, mimeType: item.mimeType, playable: Self.playableTypes)
    }

    private static let playableTypes = Set(AVURLAsset.audiovisualMIMETypes().map { $0.lowercased() })

    /// AVFoundation picks its parser from Content-Type. Telegram's MIME type is
    /// whatever the sender's app wrote (audio/x-flac, application/octet-stream),
    /// so the type is taken from the name, as the engine's stream does for
    /// other locations, unless only the sender's is one AVFoundation plays.
    static func contentType(fileName: String, mimeType: String, playable: Set<String>) -> String {
        let sent = !mimeType.isEmpty && mimeType.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }) ? mimeType : nil
        let named = TelegramRangeServer.namedTypes[(fileName as NSString).pathExtension.lowercased()]
        if let named, playable.contains(named) { return named }
        if let sent, playable.contains(sent.lowercased()) { return sent }
        return named ?? sent ?? "application/octet-stream"
    }

    /// The same table as the engine's contentTypeFor (Engine/core/stream.go).
    static let namedTypes: [String: String] = [
        "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "qt": "video/quicktime", "3gp": "video/3gpp",
        "m4a": "audio/mp4", "m4b": "audio/mp4", "alac": "audio/mp4", "aac": "audio/aac", "mp3": "audio/mpeg",
        "wav": "audio/wav", "aif": "audio/aiff", "aiff": "audio/aiff", "aifc": "audio/aiff", "caf": "audio/x-caf",
        "flac": "audio/flac", "opus": "audio/ogg", "ogg": "audio/ogg", "oga": "audio/ogg",
        "mkv": "video/x-matroska", "webm": "video/webm", "avi": "video/x-msvideo",
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif", "heic": "image/heic", "webp": "image/webp",
    ]

    private func accept(_ connection: NWConnection) {
        guard !closed, clients.count < 16 else { connection.cancel(); return }
        let key = UUID()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: Task { await self?.clientDisconnected(key) }
            default: break
            }
        }
        connection.start(queue: queue)
        let task = Task { await serve(connection, key: key) }
        clients[key] = (connection, task)
        // Header/connection lifetime bounds also release a stalled player.
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in Task { await self?.expireHeader(key) } }
    }

    private func clientDisconnected(_ key: UUID) { clients[key]?.1.cancel() }

    private var headersReceived: Set<UUID> = []
    private func expireHeader(_ key: UUID) {
        if !headersReceived.contains(key), let client = clients[key] { client.1.cancel(); client.0.cancel() }
    }

    private func receive(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: complete ? URLError(.networkConnectionLost) : URLError(.badServerResponse)) }
            }
        }
    }

    private func send(_ data: Data, to connection: NWConnection) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func respond(_ status: String, fields: [String: String] = [:], to connection: NWConnection) async throws {
        var headers = fields
        headers["Cache-Control"] = "no-store"
        headers["Connection"] = "close"
        if headers["Content-Length"] == nil { headers["Content-Length"] = "0" }
        let text = "HTTP/1.1 \(status)\r\n" + headers.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
        try await send(Data(text.utf8), to: connection)
    }

    /// Host literal and exact token prevent DNS rebinding and cross-session access.
    static func authorized(host: String, target: String, port: UInt16, token: String) -> Bool {
        guard host == "127.0.0.1:\(port)" || host == "127.0.0.1" else { return false }
        let parts = target.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].isEmpty else { return false }
        let left = Array(parts[1].utf8), right = Array(token.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices { difference |= left[index] ^ right[index] }
        return difference == 0
    }

    private func serve(_ connection: NWConnection, key: UUID) async {
        defer { connection.cancel(); clients.removeValue(forKey: key); headersReceived.remove(key) }
        var sentHeader = false
        do {
            var raw = Data()
            while raw.range(of: Data("\r\n\r\n".utf8)) == nil {
                let part = try await receive(connection)
                guard raw.count + part.count <= 16_384 else { try await respond("431 Request Header Fields Too Large", to: connection); return }
                raw.append(part)
                try Task.checkCancellation()
            }
            headersReceived.insert(key)
            let text = String(decoding: raw, as: UTF8.self)
            let lines = text.components(separatedBy: "\r\n")
            let request = lines[0].split(separator: " ")
            guard request.count == 3, request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else { try await respond("400 Bad Request", to: connection); return }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if line.isEmpty { break }
                guard let colon = line.firstIndex(of: ":") else { try await respond("400 Bad Request", to: connection); return }
                let name = line[..<colon].lowercased()
                guard headers[name] == nil else { try await respond("400 Bad Request", to: connection); return }
                headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard let port = listener?.port?.rawValue, Self.authorized(host: headers["host"] ?? "", target: String(request[1]), port: port, token: token) else {
                try await respond("404 Not Found", to: connection); return
            }
            guard request[0] == "GET" || request[0] == "HEAD" else { try await respond("405 Method Not Allowed", fields: ["Allow": "GET, HEAD"], to: connection); return }
            requests += 1
            let span: TelegramHTTPRange?
            do { span = try TelegramHTTPRange.parse(headers["range"], size: item.size) }
            catch { try await respond("416 Range Not Satisfiable", fields: ["Content-Range": "bytes */\(item.size)"], to: connection); return }
            var fields = ["Content-Type": safeContentType, "Accept-Ranges": "bytes", "Content-Length": String(span?.length ?? item.size)]
            if let span { ranged += 1; fields["Content-Range"] = "bytes \(span.start)-\(span.end)/\(item.size)" }
            var offset = span?.start ?? 0
            var remaining = span?.length ?? item.size
            // Read the first bounded chunk before committing headers, so a
            // Telegram read failure can still become a proper 502 response.
            var first: Data?
            if request[0] == "GET", remaining > 0 { first = try await read(offset: offset, length: Int(min(Int64(Self.chunkSize), remaining))) }
            try await respond(span == nil ? "200 OK" : "206 Partial Content", fields: fields, to: connection)
            sentHeader = true
            guard request[0] == "GET" else { return }
            while remaining > 0 {
                try Task.checkCancellation()
                let count = Int(min(Int64(Self.chunkSize), remaining))
                let chunk: Data
                if let ready = first { chunk = ready; first = nil }
                else { chunk = try await read(offset: offset, length: count) }
                guard !chunk.isEmpty, chunk.count <= count else { throw Self.incompleteRead }
                // Header delivery above can suspend after obtaining the first chunk.
                guard !closed, item.audio?.rendition?.isCurrent != false else { throw CancellationError() }
                try await send(chunk, to: connection)
                offset += Int64(chunk.count); remaining -= Int64(chunk.count)
            }
        } catch {
            if !Task.isCancelled, !closed, !(error is NWError) {
                lastFailure = TelegramEngineAdapter.failure(error)
                if !sentHeader { try? await respond("502 Bad Gateway", to: connection) }
            }
        }
    }

    static func validRead(offset: Int64, length: Int, size: Int64) -> Bool {
        offset >= 0 && length > 0 && length <= chunkSize && offset <= size && Int64(length) <= size - offset
    }

    private func read(offset: Int64, length: Int) async throws -> Data {
        try Task.checkCancellation()
        guard !closed, Self.validRead(offset: offset, length: length, size: item.size) else { throw TelegramHTTPRange.InvalidRange() }
        let data = try await service.read(item.id, offset: offset, length: length, purpose: .preview,
                                          expectedAccountID: expectedAccountID, expectedAudioRevision: item.audio?.revisionKey, rendition: item.audio?.rendition)
        guard !closed, item.audio?.rendition?.isCurrent != false else { throw CancellationError() }
        bytes += Int64(data.count)
        try Task.checkCancellation()
        guard data.count <= length else { throw Self.incompleteRead }
        musicHeader?.observe(data, offset: offset)
        return data
    }
}
