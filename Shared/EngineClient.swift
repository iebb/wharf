import Foundation
import Synchronization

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

    // Staged Email and Telegram copies build a new request but forward dst.
    // Keep the proof on that spec so it survives until the actual Go start.
    var pickedDestination: PickedDirectoryProof? = nil

    enum CodingKeys: String, CodingKey {
        case kind, root, host, port, user, pass, keyPEM, keyPass, hostKey, share, guest
        case url, endpoint, region, accessKey, secretKey, provider
    }
}

/// A small, local filesystem signature. POSIX change time catches in-place
/// replacement even when a copy preserves the original modification time.
struct DownloadFileIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
    /// Only a selected directory has this in-process proof. Never set on downloads.
    var directoryStamp: String? = nil
}

struct LocalTransferVersion: Codable, Equatable, Sendable {
    let identity: DownloadFileIdentity
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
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
    /// Native Telegram sends only. Never serialize the confirmed owner into
    /// engine JSON, transfer history or any diagnostics from the Go bridge.
    var expectedTelegramAccountID: Int64? = nil
    /// Native Telegram operations only. Never cross the Go/JSON boundary.
    var telegramBrowseSession: TelegramBrowseSession? = nil
    var expectedAudio: EngineAudioMetadata? = nil
    #if !WHARF_SHARE_EXTENSION
    var telegramMusicDownload: TelegramMusicDownload? = nil
    /// The local item confirmed for Delete, not a fresh lookup at dispatch.
    var expectedLocalDelete: DownloadFileIdentity? = nil
    // Carry the exact selection across the asynchronous engine queue.
    var expectedMoveFile: LocalTransferVersion? = nil
    #endif
    var expectedReplacementFile: LocalTransferVersion? = nil
    /// An approved local Copy source must survive the native admission queue.
    var expectedCopyFile: LocalTransferVersion? = nil

    enum CodingKeys: String, CodingKey {
        case op, spec, path, newPath, isDir, action, src, dst, srcPath, dstPath, replace, id
        case host, port, trustedHostKey, data, maxBytes, expected, createOnly, cursor, search, filter, limit
        case offset, expectedSize
        #if !WHARF_SHARE_EXTENSION
        case expectedLocalDelete, expectedMoveFile
        #endif
        case expectedReplacementFile, expectedCopyFile
    }
}

/// The content an editor opened, as measured by the engine.
struct FileVersion: Codable, Hashable, Sendable {
    var size: Int64
    var modTime: String?
    var sha256: String
}

/// A connection UUID can be reused for a new account or login. An old
/// request may only publish into the identity and login it started with.
struct TelegramBrowseSession: Hashable, Sendable {
    let connection: UUID
    let account: String
    let generation: UInt64

    var ownerID: Int64? {
        guard let value = Int64(account), value > 0, String(value) == account else { return nil }
        return value
    }
}

/// A native provider can revoke a rendition while an image is decoding or
/// waiting in the queue. The predicate is never part of equality or storage.
struct TelegramMusicBinding: Hashable, Sendable {
    let session: TelegramBrowseSession
    let directory: String
    let handle: String
    let revision: String
    let token: UUID
    let isCurrent: @Sendable () -> Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token && lhs.session == rhs.session && lhs.handle == rhs.handle
            && lhs.directory == rhs.directory && lhs.revision == rhs.revision
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(token); hasher.combine(session); hasher.combine(handle)
        hasher.combine(directory); hasher.combine(revision)
    }
}

/// Display only; not a filename, file identity or persistent cache record.
struct EngineAudioMetadata: Hashable, Sendable {
    var title: String?
    var artist: String?
    var duration: TimeInterval?
    var artworkKey: String?
    var revisionKey: String? = nil
    var binding: TelegramMusicBinding? = nil
    /// Positive, in-memory permission for this specific message and chat.
    var allowsPlaylist = false

    func matches(session: TelegramBrowseSession?, directory: String, handle: String) -> Bool {
        guard let binding, binding.session.ownerID != nil, binding.session == session,
              binding.directory == directory, binding.handle == handle, binding.revision == revisionKey, !binding.revision.isEmpty else { return false }
        return binding.isCurrent()
    }
}

/// In-memory only. A delayed reader or artwork handler can outlive the
/// authorization that produced a listing, even after the same place is readded.
final class MusicScope: Hashable, Sendable {
    let id = UUID()
    private let active = Mutex(true)
    var isCurrent: Bool { active.withLock { $0 } }
    func retire() { active.withLock { $0 = false } }
    static func == (lhs: MusicScope, rhs: MusicScope) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct EngineItem: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var path: String
    var isDir: Bool
    var size: Int64
    var hasSize: Bool
    var modTime: String?
    var count: Int64?
    var audio: EngineAudioMetadata? = nil
    var musicScope: MusicScope? = nil
    var id: String { path }

    enum CodingKeys: String, CodingKey { case name, path, isDir, size, hasSize, modTime, count }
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
    var openedAudio: EngineAudioMetadata? = nil
    #if !WHARF_SHARE_EXTENSION
    /// File actually installed by the native no-replace commit, not a later occupant.
    var telegramDownloadIdentity: DownloadFileIdentity? = nil
    #endif

    enum CodingKeys: String, CodingKey {
        case items, fingerprint, hostKey, algorithm, id, state, bytes, total, hasTotal, error, code
        case sourcePresent, destinationExists, destinationBytes, newNames, resumes, backgroundCompletion
        case backends, rangeServer, exists, size, isDir, hasSize, url, seekable, contentType, requests, ranged
        case data, modTime, sha256, writable, method, tempName, backupName, retained, leftover, nextCursor
        case mailboxes, emailAttachments
    }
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

    /// Dropbox Sample has no engine spec, including in the opted-in app.
    static func rejectsDropboxSample(_ request: EngineRequest) -> Bool {
        [request.spec, request.src, request.dst].contains { $0?.kind == "dropboxSample" }
            || request.id?.hasPrefix("dropbox-sample-") == true
    }

    static func rejectsSampleFixture(_ request: EngineRequest) -> Bool {
        rejectsDropboxSample(request) || [request.spec, request.src, request.dst].contains { ["oneDriveSample", "googleDriveSample"].contains($0?.kind ?? "") }
            || request.id?.hasPrefix("onedrive-sample-") == true
            || request.id?.hasPrefix("google-drive-sample-") == true
    }

    static func call(_ request: EngineRequest) async throws -> EngineResponse {
        guard !rejectsSampleFixture(request) else { throw EngineFailure(code: "denied", message: "", data: nil) }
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
        guard !rejectsSampleFixture(request), !request.op.hasPrefix("email"), request.spec?.kind != "imap", request.src?.kind != "imap", request.dst?.kind != "imap" else {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        let dispatchQueue: DispatchQueue
        switch request.op {
        case "cacheStart", "cacheHTTPSFixtureStart":
            // Fixture starts must carry the one-shot dispatch permit.
            throw EngineFailure(code: "denied", message: "", data: nil)
        case "cacheStatus", "cacheCancel":
            #if DEBUG && !WHARF_SHARE_EXTENSION && targetEnvironment(simulator)
            guard OfflinePlaybackPilot.enabled else { throw EngineFailure(code: "denied", message: "", data: nil) }
            dispatchQueue = offlineCacheQueue
            #else
            throw EngineFailure(code: "denied", message: "", data: nil)
            #endif
        default:
            dispatchQueue = request.op == "readRange" ? readQueue : queue
        }
        return try await run(request, on: dispatchQueue)
    }

    #if !WHARF_SHARE_EXTENSION
    static func callEmailGo(_ request: EngineRequest, shouldRun: @escaping @Sendable () -> Bool = { true }) async throws -> EngineResponse {
        guard !rejectsSampleFixture(request), EmailEngine.enabled else { throw EngineFailure(code: "denied", message: "", data: nil) }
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

    #if DEBUG && targetEnvironment(simulator) && !WHARF_SHARE_EXTENSION
    // Unlike ordinary provider operations, these bridge calls only register or
    // inspect a job. Their worker owns all transport I/O, on its own goroutine.
    static let offlineCacheQueue = DispatchQueue(label: "ad.neko.wharf.engine.offline-cache")

    // Pass only a number through C. Go can ask after Swift's start returns;
    // retired/closed identifiers are denied, never dereferenced as pointers.
    private static let cachePermits = Mutex((next: UInt64(0), jobs: [UInt64: OfflineCacheDispatchGate]()))
    private static let cachePermit: @convention(c) (UInt64) -> Int32 = { token in
        let gate = cachePermits.withLock { $0.jobs[token] }
        return gate?.allowsWorkerDispatch == true ? 1 : 0
    }

    private static func registerCachePermit(_ gate: OfflineCacheDispatchGate) -> UInt64 {
        cachePermits.withLock {
            $0.next += 1
            $0.jobs[$0.next] = gate
            return $0.next
        }
    }

    private static func releaseCachePermit(_ token: UInt64) {
        cachePermits.withLock { $0.jobs[token] = nil }
    }

    enum OfflineCacheStart: Sendable {
        case anonymous(connectionID: UUID)
        #if WHARF_OFFLINE_HTTPS_QA
        case authenticated
        #endif
    }

    #if WHARF_OFFLINE_HTTPS_QA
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
    #endif

    /// Enqueue synchronously so every deliberate action is covered by its store
    /// reservation even before the bridge begins preparing its request.
    /// A false result proves no start reached Go. Throws require status to be checked.
    static func enqueueOfflineCacheStart(_ kind: OfflineCacheStart, origin: String,
                                         fixture: OfflinePlaybackPilot.Fixture, reservation: OfflinePlaybackReservation,
                                         completion: @escaping @Sendable (Result<Bool, EngineFailure>) -> Void) {
        offlineCacheQueue.async {
            guard reservation.dispatch.isOpen else { completion(.success(false)); return }
            let key = reservation.id.uuidString
            let expected = FileVersion(size: fixture.bytes, modTime: nil, sha256: fixture.sha256)
            do {
                let text: String
                switch kind {
                case .anonymous(let connectionID):
                    guard let manifest = OfflinePlaybackPilot.manifest, manifest.origin == origin, manifest.files.contains(fixture),
                          (KeychainStore.get(account: KeychainStore.passwordAccount(connectionID)) ?? "").isEmpty else {
                        throw EngineFailure(code: "denied", message: "", data: nil)
                    }
                    text = try encode(EngineRequest(op: "cacheStart", spec: EngineSpec(kind: "webdav", url: origin),
                        path: fixture.path, dst: EngineSpec(kind: "local", root: reservation.directory.path),
                        id: key, maxBytes: reservation.allowance, expected: expected))
                #if WHARF_OFFLINE_HTTPS_QA
                case .authenticated:
                    guard let catalog = OfflinePlaybackHTTPSFixture.catalog, catalog.origin == origin, catalog.files.contains(fixture) else {
                        throw EngineFailure(code: "denied", message: "", data: nil)
                    }
                    guard let password = OfflinePlaybackHTTPSCredential.read() else {
                        throw EngineFailure(code: "credential-missing", message: "", data: nil)
                    }
                    text = try encode(HTTPSFixtureStart(id: key, origin: origin, path: fixture.path, stage: reservation.directory.path,
                                                        maxBytes: reservation.allowance, expected: expected, password: password))
                #endif
                }
                let token = registerCachePermit(reservation.dispatch)
                guard reservation.dispatch.claimDispatch(release: { releaseCachePermit(token) }, cancel: {
                    // A close can race with start inside this queue, but cancel
                    // cannot run until that start returns, even on a bad reply.
                    offlineCacheQueue.async { _ = try? callSync(EngineRequest(op: "cacheCancel", id: key)) }
                }) else {
                    releaseCachePermit(token)
                    completion(.success(false))
                    return
                }
                _ = try dispatch(text, permitToken: token)
                completion(.success(true))
            } catch {
                completion(.failure(EngineFailure(code: (error as? EngineFailure)?.code ?? "other", message: "", data: nil)))
            }
        }
    }
    #endif

    #if !WHARF_SHARE_EXTENSION
    /// Only an in-memory lookup by device/inode. Do not enqueue behind the
    /// mutation we're trying to snapshot, or wait for its removal lock.
    static func localDirectoryStamp(_ identity: DownloadFileIdentity) -> String? {
        let request = EngineRequest(op: "localDirectoryStamp", spec: EngineSpec(kind: "local"),
                                    isDir: true, expectedLocalDelete: identity)
        guard let stamp = try? callSync(request).data?.id, !stamp.isEmpty else { return nil }
        return stamp
    }
    #endif

    private static func callSync(_ request: EngineRequest) throws -> EngineResponse {
        try dispatch(encode(request), destination: request.op == "transferStart" ? request.dst : nil)
    }

    private static func encode(_ request: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
    }

    private static func dispatch(_ text: String, permitToken: UInt64? = nil, destination: EngineSpec? = nil) throws -> EngineResponse {
        let response = try text.withCString { pointer -> String in
            // After the queue hop and encoding, with no suspension before WharfCall.
            if let destination { try destination.pickedDestination?.verify(destination) }
            #if DEBUG && targetEnvironment(simulator) && !WHARF_SHARE_EXTENSION
            let result: UnsafeMutablePointer<CChar>?
            if let permitToken { result = WharfCacheStart(pointer, permitToken, cachePermit) }
            else { result = WharfCall(pointer) }
            #else
            let result = WharfCall(pointer)
            #endif
            guard let raw = result else { return "{\"ok\":false,\"code\":\"other\"}" }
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

    var openedAudio: EngineAudioMetadata? = nil

    static func open(spec: EngineSpec, path: String, telegramBrowseSession: TelegramBrowseSession? = nil,
                     expectedAudio: EngineAudioMetadata? = nil) async throws -> StreamSession {
        let data = try await EngineClient.call(EngineRequest(op: "streamOpen", spec: spec, path: path,
            telegramBrowseSession: telegramBrowseSession, expectedAudio: expectedAudio)).data
        guard let data, let id = data.id, let raw = data.url, let url = URL(string: raw) else {
            throw EngineFailure(code: "other", message: "", data: nil)
        }
        return StreamSession(id: id, url: url, size: data.hasSize == true ? data.size : nil, seekable: data.seekable ?? false,
                             openedAudio: data.openedAudio)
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
