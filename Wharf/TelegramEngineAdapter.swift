import Foundation
import CryptoKit
import UniformTypeIdentifiers
import WharfTelegram

/// The UI configures the same service the engine uses. A connection UUID is
/// the only account locator in EngineSpec; credentials never enter engine JSON.
actor TelegramProviderRegistry {
    static let shared = TelegramProviderRegistry()
    private var services: [String: TelegramService] = [:]
    private var configured: Set<String> = []
    /// Connections being signed out. No new operation may get a service.
    private var closing: Set<String> = []

    /// The connection's service, configured with the build's app credentials.
    /// Throws `TelegramError.notConfigured` when the build has none, and
    /// `TelegramError.notSignedIn` while the connection is signing out.
    func service(for connectionID: UUID) async throws -> TelegramService {
        let key = connectionID.uuidString
        guard !closing.contains(key) else { throw TelegramError.notSignedIn }
        let service = service(connectionID: key)
        if !configured.contains(key) {
            try await service.configure(TelegramCredentialProvider.credentials())
            // Sign-out may have started while configure was suspended.
            guard !closing.contains(key), services[key] === service else { throw TelegramError.notSignedIn }
            configured.insert(key)
        }
        return service
    }

    /// Do not recreate a service when examining an old failure. A reconnect
    /// can replace the instance or sign back in on the existing instance.
    func stillRevoked(_ loss: TelegramService.Revocation) async -> Bool {
        let key = loss.connection.uuidString
        guard case .signedOut = await loss.source.authorizationState() else { return false }
        return services[key] === loss.source && !closing.contains(key)
    }

    func beginClosing(_ connectionID: UUID) { closing.insert(connectionID.uuidString) }
    func endClosing(_ connectionID: UUID) { closing.remove(connectionID.uuidString) }
    func isClosing(_ connectionID: String) -> Bool { closing.contains(UUID(uuidString: connectionID)?.uuidString ?? connectionID) }

    /// For sign-out only, which runs while the connection is closing. Configured
    /// when possible so the remote logout can reach Telegram; without app
    /// credentials the session can still be deleted locally.
    func serviceForSignOut(_ connectionID: UUID) async -> TelegramService {
        let key = connectionID.uuidString
        let service = service(connectionID: key)
        if !configured.contains(key), (try? await service.configure(TelegramCredentialProvider.credentials())) != nil {
            configured.insert(key)
        }
        return service
    }

    func service(connectionID: String) -> TelegramService {
        if let service = services[connectionID] { return service }
        let service = TelegramService(store: TelegramSessionStore(keychainService: "ad.neko.wharf.telegram", connectionID: connectionID))
        services[connectionID] = service
        return service
    }

    func configure(connectionID: String, credentials: TelegramAPICredentials) async throws {
        let key = UUID(uuidString: connectionID)?.uuidString ?? connectionID
        try await service(connectionID: key).configure(credentials)
        configured.insert(key)
    }

    func remove(for connectionID: UUID) async { await remove(connectionID: connectionID.uuidString) }

    /// Call after explicit logout/removal. Close consumers before dropping the
    /// registry entry so no preview can continue using that account.
    func remove(connectionID: String) async {
        await TelegramEngineAdapter.shared.close(connectionID: connectionID)
        services.removeValue(forKey: connectionID)
        configured.remove(connectionID)
    }
}

/// Each hierarchy component is deterministic, sorted JSON in base64url.
/// These are routing identities (peer/message/attachment IDs), never session credentials.
struct TelegramRoute: Codable, Hashable, Sendable {
    var folder: TelegramFolder?
    var media: TelegramMediaID?
    var topics: Bool = false

    static func folder(_ folder: TelegramFolder, topics: Bool = false) -> TelegramRoute {
        TelegramRoute(folder: folder, topics: topics)
    }
    static func media(_ id: TelegramMediaID) -> TelegramRoute { TelegramRoute(folder: id.folder, media: id) }

    func component() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return "tg1-" + (try encoder.encode(self)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func appending(to root: String) throws -> String {
        [root.trimmingCharacters(in: CharacterSet(charactersIn: "/")), try component()].filter { !$0.isEmpty }.joined(separator: "/")
    }

    static func decode(_ path: String) throws -> TelegramRoute? {
        guard let last = path.split(separator: "/").last else { return nil }
        guard last.hasPrefix("tg1-"), last.count < 16_384 else { throw invalidPath }
        var value = String(last.dropFirst(4)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        guard let data = Data(base64Encoded: value), let route = try? JSONDecoder().decode(Self.self, from: data),
              route.folder != nil, route.media == nil || route.folder == route.media?.folder else { throw invalidPath }
        return route
    }
    private static var invalidPath: EngineFailure { EngineFailure(code: "notfound", message: "Open this item from the Telegram listing again.", data: nil) }
}

/// Resolve a connection only for the owner who confirmed the send. A UUID
/// can outlive the login; a successful chat lookup is not an ownership check.
protocol TelegramSendService: Sendable {
    func authorizationState() async -> TelegramAuthorizationState
    func chat(_ peer: TelegramPeer, expectedAccountID: Int64) async throws -> TelegramChat
    func upload(_ fileURL: URL, fileName: String, mimeType: String, to folder: TelegramFolder,
                expectedAccountID: Int64, progress: @Sendable (TelegramUploadProgress) -> Void) async throws -> TelegramMediaItem
}

extension TelegramService: TelegramSendService {}

struct TelegramSendTarget: Sendable {
    private let owner: Int64
    private let service: any TelegramSendService
    private let folder: TelegramFolder

    init(request: EngineRequest, folder: TelegramFolder,
         resolve: @Sendable () async throws -> any TelegramSendService) async throws {
        guard let expected = request.expectedTelegramAccountID, expected > 0,
              let destination = request.dst, destination.kind == "telegram",
              (try? TelegramRoute.decode(destination.root)) == TelegramRoute.folder(folder),
              folder.peer.id > 0, folder.topicID.map({ $0 > 0 }) ?? true else {
            throw TelegramUploadFailure.accountNotVerified
        }
        owner = expected
        self.folder = folder
        do { service = try await resolve() }
        catch is CancellationError { throw CancellationError() }
        catch { throw TelegramUploadFailure.accountNotVerified }
        try await verifyOwner()
        let chat = try await service.chat(folder.peer, expectedAccountID: owner)
        try await verifyOwner()
        // A refreshed access hash is not a new chat. Check the stable peer
        // identity, not its display name or the fact that it is writable.
        guard chat.peer.kind == folder.peer.kind, chat.peer.id == folder.peer.id,
              folder.topicID == nil || chat.isForum else { throw TelegramUploadFailure.accountNotVerified }
        guard chat.canSendMedia else { throw TelegramError.sendMediaForbidden }
    }

    private func ownerMatches() async -> Bool {
        guard case .signedIn(let actual) = await service.authorizationState() else { return false }
        return actual.userID == owner
    }

    private func verifyOwner() async throws {
        guard await ownerMatches() else { throw TelegramUploadFailure.accountNotVerified }
        try Task.checkCancellation()
    }

    func send(_ file: URL, name: String, mimeType: String,
              progress: @Sendable (TelegramUploadProgress) -> Void) async throws -> TelegramMediaItem {
        // Staging can take minutes. The service also verifies inside its actor
        // on entry, before each new part attempt, and at message dispatch.
        try await verifyOwner()
        guard let staged = DownloadDestination.version(at: file), staged.size > 0 else {
            throw EngineFailure(code: "send-preparation-failed", message: "", data: nil)
        }
        let sent: TelegramMediaItem
        do {
            sent = try await service.upload(file, fileName: name, mimeType: mimeType, to: folder,
                                            expectedAccountID: owner, progress: progress)
        } catch let failure as TelegramUploadFailure {
            throw failure
        } catch {
            // Only the service knows whether sendMedia was dispatched. Even
            // cancellation here isn't proof that the message wasn't posted.
            throw TelegramUploadFailure.unconfirmed
        }
        // After dispatch, a mismatched reply is not evidence of refusal. A
        // duplicate display name can be disambiguated; the original cannot.
        guard sent.id.folder == folder, sent.id.messageID > 0, sent.size == staged.size,
              (sent.originalName ?? sent.fileName).utf8.elementsEqual(name.utf8),
              await ownerMatches() else { throw TelegramUploadFailure.unconfirmed }
        return sent
    }
}

actor TelegramEngineAdapter {
    static let shared = TelegramEngineAdapter()
    private var streams: [String: (String, TelegramRangeServer)] = [:]
    private var streamGenerations: [String: UUID] = [:]
    // Ambiguous display names are kept as multiple paths and never guessed.
    private var names: [String: [String: Set<String>]] = [:]
    private struct Job {
        var connectionIDs: Set<String>
        var data: EngineData
        var task: Task<Void, Never>?
        var goID: String?
        var canceled = false
        var retainStaging = false
    }
    private var jobs: [String: Job] = [:]
    private var cleanedInterruptedStaging = false

    nonisolated static func handles(_ request: EngineRequest) -> Bool {
        [request.spec, request.src, request.dst].contains { $0?.kind == "telegram" }
            || request.id?.hasPrefix("telegram-") == true
    }

    func call(_ request: EngineRequest) async throws -> EngineResponse {
        #if DEBUG && targetEnvironment(simulator)
        // This player has an injected local stream, never a real account.
        // Even a manual Share during a capture must not open a provider.
        let environment = ProcessInfo.processInfo.environment
        if environment["WHARF_SAMPLE_SONG"] != nil || environment["WHARF_SAMPLE_PLAYLIST"] != nil { throw notFound }
        #endif
        do { return try await dispatch(request) }
        catch {
            // A refused admission never started the upload worker.
            if request.op == "transferStart", request.dst?.kind == "telegram" { throw Self.sendFailure(error) }
            throw Self.failure(error)
        }
    }

    private func dispatch(_ request: EngineRequest) async throws -> EngineResponse {
        switch request.op {
        case "transferStart": return try startTransfer(request)
        case "transferStatus":
            guard let id = request.id, let job = jobs[id] else { throw notFound }
            return success(job.data)
        case "transferCancel":
            guard let id = request.id else { throw notFound }
            await cancel(id)
            return success(EngineData(id: id))
        case "streamStats":
            guard let id = request.id, let server = streams[id]?.1 else { throw notFound }
            return success(await server.stats())
        case "streamClose":
            if let id = request.id, let server = streams.removeValue(forKey: id)?.1 { await server.close() }
            return success()
        case "list", "telegramList": return try await list(request)
        case "stat", "readText", "streamOpen", "telegramThumbnail":
            guard let spec = request.spec else { throw notFound }
            let connection = UUID(uuidString: spec.user)?.uuidString ?? spec.user
            let streamGeneration = streamGenerations[connection]
            let browse = request.telegramBrowseSession
            if let browse {
                guard browse.ownerID != nil, browse.connection.uuidString == connection else { throw CancellationError() }
            }
            if let expected = request.expectedAudio {
                guard let path = request.path, expected.matches(session: browse, directory: spec.root, handle: path) else { throw CancellationError() }
            }
            let route = try await resolve(spec, path: request.path ?? "")
            if request.op == "stat", route?.media == nil {
                return success(EngineData(exists: true, isDir: true, hasSize: false))
            }
            guard let id = route?.media else { throw notFound }
            let service = try await telegramService(spec)
            let item = try await service.item(id, expectedAccountID: browse?.ownerID)
            switch request.op {
            case "stat": return success(EngineData(exists: true, size: item.size > 0 ? item.size : nil, isDir: false, hasSize: item.size > 0, modTime: timestamp(item.date), writable: false))
            case "readText":
                guard !item.isProtected else { throw TelegramError.protectedContent }
                let maximum = min(max(1, request.maxBytes ?? (5 << 20)), 5 << 20)
                guard item.size > 0 else {
                    throw EngineFailure(code: "unsupported", message: "Telegram didn't report this file's size.", data: nil)
                }
                guard item.size <= maximum else {
                    throw EngineFailure(code: "too-large", message: "", data: EngineData(size: item.size))
                }
                var payload = Data()
                while Int64(payload.count) < item.size {
                    try Task.checkCancellation()
                    let count = Int(min(Int64(TelegramRangeServer.chunkSize), item.size - Int64(payload.count)))
                    let part = try await service.read(item.id, offset: Int64(payload.count), length: count, purpose: .export)
                    guard !part.isEmpty, part.count <= count else { throw TelegramRangeServer.incompleteRead }
                    payload.append(part)
                }
                return success(EngineData(size: item.size, data: payload.base64EncodedString(), modTime: timestamp(item.date),
                                          sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(), writable: false))
            case "telegramThumbnail":
                let data = try await service.thumbnail(item.id)
                return success(EngineData(data: data?.base64EncodedString()))
            default:
                guard item.size > 0 else {
                    throw EngineFailure(code: "unsupported", message: "Telegram didn't report this file's size, so it can't be streamed.", data: nil)
                }
                guard streamGenerations[connection] == streamGeneration else { throw CancellationError() }
                let audio = try Self.audioMetadata(for: item, root: spec.root, session: browse)
                // A legacy route can still play, but cannot claim another
                // attachment's display data or revive an old queue rendition.
                if let expected = request.expectedAudio {
                    guard item.id == id, expected == audio, expected.binding?.isCurrent() == true else { throw CancellationError() }
                }
                let server = try TelegramRangeServer(service: service, item: item, expectedAccountID: browse?.ownerID,
                                                     openedAudio: item.id == id ? audio : nil)
                // Register before suspending, so account cleanup can cancel startup too.
                streams[server.id] = (connection, server)
                do {
                    let data = try await server.open()
                    guard streams[server.id] != nil, streamGenerations[connection] == streamGeneration,
                          audio?.binding?.isCurrent() != false else {
                        throw CancellationError()
                    }
                    return success(data)
                } catch {
                    streams.removeValue(forKey: server.id)
                    await server.close()
                    throw error
                }
            }
        default:
            throw EngineFailure(code: "unsupported", message: "Telegram items are read-only. Copy a file to a chat to send a new message.", data: nil)
        }
    }

    private func list(_ request: EngineRequest) async throws -> EngineResponse {
        guard let spec = request.spec else { throw notFound }
        let browse = request.telegramBrowseSession
        if let browse {
            guard browse.ownerID != nil, UUID(uuidString: spec.user) == browse.connection else { throw CancellationError() }
        }
        let service = try await telegramService(spec)
        let route = try await resolve(spec, path: request.path ?? "")
        guard route?.media == nil else { throw notFound }
        let root: String
        if let path = request.path, !path.isEmpty {
            root = path.contains("/") ? path : [spec.root, path].filter { !$0.isEmpty }.joined(separator: "/")
        } else { root = spec.root.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        let cursor = try decodeCursor(request.cursor)
        let filter = try mediaFilter(request.filter)
        let limit = min(max(1, request.limit ?? 50), 100)
        var items: [EngineItem] = []
        var next: TelegramPageCursor?
        if let query = request.search?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            guard let folder = route?.folder, route?.topics != true else {
                throw EngineFailure(code: "unsupported", message: "Open a chat or topic to search its files.", data: nil)
            }
            let page = try await service.search(query, in: folder, filter: filter, after: cursor, limit: limit, expectedAccountID: browse?.ownerID)
            items = try page.items.map { try Self.engineItem($0, root: root, session: browse) }
            next = page.next
        } else if let route, let folder = route.folder {
            if route.topics {
                let page = try await service.topics(in: folder.peer, after: cursor)
                if cursor == nil {
                    items.append(try folderItem("All Media", route: .folder(folder), root: root))
                }
                items += try page.items.map { try folderItem($0.title, route: .folder($0.folder), root: root) }
                next = page.next
            } else {
                let page = try await service.media(in: folder, filter: filter, after: cursor, limit: limit, expectedAccountID: browse?.ownerID)
                items = try page.items.map { try Self.engineItem($0, root: root, session: browse) }
                next = page.next
            }
        } else {
            let page = try await service.chats(after: cursor)
            items = try page.items.map { chat in
                try folderItem(chat.title, route: .folder(TelegramFolder(peer: chat.peer), topics: chat.isForum), root: root)
            }
            next = page.next
        }
        cache(items, spec: spec, root: root)
        return success(EngineData(items: items, nextCursor: try next.map { try JSONEncoder().encode($0).base64EncodedString() }))
    }

    nonisolated static func engineItem(_ item: TelegramMediaItem, root: String, session: TelegramBrowseSession? = nil) throws -> EngineItem {
        EngineItem(name: item.fileName, path: try TelegramRoute.media(item.id).appending(to: root), isDir: false,
                   size: max(0, item.size), hasSize: item.size > 0, modTime: ISO8601DateFormatter().string(from: item.date),
                   audio: try audioMetadata(for: item, root: root, session: session))
    }

    nonisolated static func audioMetadata(for item: TelegramMediaItem, root: String, session: TelegramBrowseSession?) throws -> EngineAudioMetadata? {
        guard item.kind == .audio || (item.kind == .document && ViewerRouter.route(for: item.fileName) == .audio),
              let audio = item.audio, let session else { return nil }
        guard let token = audio.rendition, token.accountID == session.ownerID, token.isCurrent,
              let revision = audio.revisionKey, !revision.isEmpty, item.id.attachment.hasPrefix("document:"),
              let parent = try TelegramRoute.decode(root), !parent.topics, parent.media == nil, parent.folder == item.id.folder else {
            throw CancellationError()
        }
        let handle = try TelegramRoute.media(item.id).component()
        let binding = TelegramMusicBinding(session: session, directory: root, handle: handle, revision: revision,
                                           token: token.id, isCurrent: { token.isCurrent })
        return EngineAudioMetadata(title: AudioTags.cleaned(audio.title), artist: AudioTags.cleaned(audio.artist),
                                   duration: item.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                                   artworkKey: audio.artworkKey == nil ? nil : binding.artworkKey,
                                   revisionKey: revision, binding: binding, allowsPlaylist: !item.isProtected)
    }

    /// In-memory only, never a Telegram operation or a read from the stream.
    func takeMusicHeader(stream: String, matching audio: EngineAudioMetadata) async -> TelegramMusicHeader? {
        await streams[stream]?.1.takeMusicHeader(matching: audio)
    }

    /// Only a listed, pinned message in this chat. Never resolve a name or
    /// refresh the message to obtain an expired cover reference.
    func musicArtwork(spec: EngineSpec, path: String, token: UUID, account: Int64, allowsRemote: Bool) async throws -> Data? {
        guard spec.kind == "telegram", account > 0,
              let parent = try TelegramRoute.decode(spec.root), !parent.topics, parent.media == nil,
              let route = try TelegramRoute.decode(path), !route.topics, let id = route.media,
              id.folder == parent.folder, id.attachment.hasPrefix("document:"),
              try TelegramRoute.media(id).appending(to: spec.root) == path else { return nil }
        try Task.checkCancellation()
        let service = try await telegramService(spec)
        try Task.checkCancellation()
        return try await service.musicArtwork(id, matching: token, account: account, allowsRemote: allowsRemote)
    }

    private func folderItem(_ name: String, route: TelegramRoute, root: String) throws -> EngineItem {
        EngineItem(name: name, path: try route.appending(to: root), isDir: true, size: 0, hasSize: false)
    }
    private func timestamp(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
    private func cacheKey(_ spec: EngineSpec, _ root: String) -> String {
        spec.user.lowercased() + "|" + (root.split(separator: "/").last.map(String.init) ?? "")
    }
    private func cache(_ items: [EngineItem], spec: EngineSpec, root: String) {
        let key = cacheKey(spec, root)
        for item in items { names[key, default: [:]][item.name, default: []].insert(item.path) }
    }

    /// Accept an opaque full path or its final component. Legacy name callers
    /// only work after listing, and duplicate names require an explicit ID.
    /// Names not yet listed (a sibling .lrc on a later page) are looked up by
    /// an exact-name search in the open chat or topic. Zero or several matches fail.
    private func resolve(_ spec: EngineSpec, path: String) async throws -> TelegramRoute? {
        if path.isEmpty { return try TelegramRoute.decode(spec.root) }
        if path.split(separator: "/").last?.hasPrefix("tg1-") == true { return try TelegramRoute.decode(path) }
        let parent = try TelegramRoute.decode(spec.root)
        let root = try parent.map { try $0.appending(to: "") } ?? ""
        var matches = names[cacheKey(spec, root)]?[path] ?? []
        // A loaded page alone cannot establish uniqueness: another message
        // with the same filename may be on a later page. Search all result
        // pages before accepting a legacy name, with a finite safety bound.
        if !path.contains("/"), let parent, parent.media == nil, !parent.topics, let folder = parent.folder {
            let service = try await telegramService(spec)
            let listed = matches
            matches = []
            var cursor: TelegramPageCursor?
            var pages = 0
            repeat {
                try Task.checkCancellation()
                let page = try await service.search(path, in: folder, filter: .all, after: cursor, limit: 100)
                let items = try page.items.filter { $0.fileName == path }.map { try Self.engineItem($0, root: root) }
                cache(items, spec: spec, root: root)
                matches.formUnion(items.map(\.path))
                if matches.count > 1 { break }
                let previous = cursor
                cursor = page.next
                pages += 1
                if cursor != nil && (pages >= 20 || cursor == previous) {
                    throw EngineFailure(code: "ambiguous", message: "Open this file from the Telegram listing to use its message identity.", data: nil)
                }
            } while cursor != nil
            // Telegram's text search doesn't reliably find a file by its full
            // name (music titles, generated names). The service gives a later
            // duplicate its own name, so one listed match is that file.
            if matches.isEmpty, listed.count == 1 { matches = listed }
        } else if !path.contains("/"), let parent, parent.media == nil, parent.topics, let folder = parent.folder {
            // A forum's topic list holds folders, not files. Titles can repeat
            // on later pages, so read every page as the media search does.
            let service = try await telegramService(spec)
            matches = []
            if path == "All Media" { matches.insert(try TelegramRoute.folder(folder).appending(to: root)) }
            var cursor: TelegramPageCursor?
            var pages = 0
            repeat {
                try Task.checkCancellation()
                let page = try await service.topics(in: folder.peer, after: cursor)
                let items = try page.items.filter { $0.title == path }.map { try folderItem($0.title, route: .folder($0.folder), root: root) }
                cache(items, spec: spec, root: root)
                matches.formUnion(items.map(\.path))
                if matches.count > 1 { break }
                let previous = cursor
                cursor = page.next
                pages += 1
                if cursor != nil && (pages >= 20 || cursor == previous) {
                    throw EngineFailure(code: "ambiguous", message: "Open this folder from the Telegram listing to use its identity.", data: nil)
                }
            } while cursor != nil
        } else {
            throw EngineFailure(code: "ambiguous", message: "Open this folder from the Telegram listing to use its identity.", data: nil)
        }
        guard !matches.isEmpty else { throw notFound }
        guard matches.count == 1, let match = matches.first else {
            throw EngineFailure(code: "ambiguous", message: "More than one file in this chat has this name. Choose it from the Telegram listing.", data: nil)
        }
        return try TelegramRoute.decode(match)
    }

    private func decodeCursor(_ string: String?) throws -> TelegramPageCursor? {
        guard let string else { return nil }
        guard string.count < 16_384, let data = Data(base64Encoded: string), let cursor = try? JSONDecoder().decode(TelegramPageCursor.self, from: data) else {
            throw EngineFailure(code: "other", message: "Refresh this Telegram listing.", data: nil)
        }
        return cursor
    }
    private func mediaFilter(_ value: String?) throws -> TelegramMediaFilter {
        switch value ?? "all" {
        case "all": return .all
        case "photosAndVideos": return .photosAndVideos
        case "audio": return .audio
        case "voiceAndRound": return .voiceAndRound
        case "documents": return .documents
        case "gifs": return .gifs
        default: throw EngineFailure(code: "unsupported", message: "Unknown Telegram media filter.", data: nil)
        }
    }
    private func telegramService(_ spec: EngineSpec) async throws -> TelegramService {
        guard spec.kind == "telegram", let id = UUID(uuidString: spec.user) else { throw notFound }
        guard await !TelegramProviderRegistry.shared.isClosing(id.uuidString) else { throw TelegramError.notSignedIn }
        #if DEBUG
        // The sample account has no session; its invented files never reach Telegram.
        if TelegramSamples.isSample(id) { throw TelegramError.notSignedIn }
        #endif
        return try await TelegramProviderRegistry.shared.service(for: id)
    }

    private func startTransfer(_ request: EngineRequest) throws -> EngineResponse {
        guard let src = request.src, let dst = request.dst, src.kind == "telegram" || dst.kind == "telegram" else { throw notFound }
        guard request.action == "copy", !(dst.kind == "telegram" && request.replace == true) else {
            throw EngineFailure(code: "unsupported", message: "Telegram supports copies only. Your original file will be retained.", data: nil)
        }
        if dst.kind == "telegram", (request.expectedTelegramAccountID ?? 0) <= 0 {
            throw TelegramUploadFailure.accountNotVerified
        }
        if let login = request.telegramBrowseSession {
            guard login.ownerID != nil, src.kind == "telegram", src.user == login.connection.uuidString,
                  dst.kind == "local", request.replace == false else { throw notFound }
        }
        guard request.telegramMusicDownload?.matches(request) != false else { throw notFound }
        let id = "telegram-transfer-" + UUID().uuidString
        let accounts = Set([src, dst].filter { $0.kind == "telegram" }.map(\.user))
        let data = EngineData(id: id, state: "waiting", bytes: 0, sourcePresent: true, resumes: false, backgroundCompletion: false)
        jobs[id] = Job(connectionIDs: accounts, data: data)
        jobs[id]?.task = Task { await runTransfer(request, id: id) }
        return success(EngineData(id: id, resumes: false, backgroundCompletion: false))
    }

    private func checkJob(_ id: String) throws {
        try Task.checkCancellation()
        guard jobs[id]?.canceled == false else { throw CancellationError() }
    }

    nonisolated static func copyDestinationPath(_ explicitPath: String?, originalName: String) -> String {
        // An explicit destination is the name chosen for the collision decision,
        // not a Telegram route, even when it looks like one.
        explicitPath ?? originalName
    }

    // The source proof predates chat lookup. Carry it across the Go queue;
    // the earlier stat only established the size, not the file to upload.
    nonisolated static func uploadStagingRequest(_ request: EngineRequest, into local: EngineSpec) -> EngineRequest {
        EngineRequest(op: "transferStart", action: "copy", src: request.src, dst: local,
                      srcPath: request.srcPath ?? "", dstPath: "payload", replace: false,
                      expectedCopyFile: request.expectedCopyFile)
    }

    private func runTransfer(_ request: EngineRequest, id: String) async {
        var staging: URL?
        do {
            try checkJob(id)
            guard let src = request.src, let dst = request.dst else { throw notFound }
            let sourcePath = request.srcPath ?? ""
            let destinationPath = request.dstPath ?? sourcePath
            var sourceItem: TelegramMediaItem?
            var sourceService: TelegramService?
            let size: Int64
            let originalName: String
            let mimeType: String
            if src.kind == "telegram" {
                guard let media = try await resolve(src, path: sourcePath)?.media else { throw notFound }
                try await request.telegramMusicDownload?.source.check()
                let service = try await telegramService(src)
                let item: TelegramMediaItem
                if let music = request.telegramMusicDownload {
                    guard media == music.source.id else { throw notFound }
                    item = try await music.source.item(using: service)
                } else {
                    item = try await service.item(media, expectedAccountID: request.telegramBrowseSession?.ownerID)
                    // A Download without the listing's lease may never acquire
                    // a song on retry or fall through to an unbound export.
                    guard request.telegramBrowseSession == nil || item.audio == nil else { throw notFound }
                }
                guard !item.isProtected else { throw TelegramError.protectedContent }
                guard item.size > 0 else {
                    throw EngineFailure(code: "unsupported", message: "Telegram didn't report this file's size.", data: nil)
                }
                sourceService = service; sourceItem = item; size = item.size
                originalName = item.fileName; mimeType = item.mimeType
            } else {
                let info = try await EngineClient.callGo(EngineRequest(op: "stat", spec: src, path: sourcePath)).data
                guard info?.exists == true, info?.isDir == false, info?.hasSize == true, let count = info?.size, count >= 0 else {
                    throw EngineFailure(code: "unsupported", message: "Choose a single file with a known size to send to Telegram.", data: nil)
                }
                size = count
                originalName = (sourcePath as NSString).lastPathComponent
                mimeType = UTType(filenameExtension: (originalName as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            }
            guard size >= 0 else { throw TelegramError.mediaUnavailable }
            // Validate target routing and write rights before fetching the file.
            var sendTarget: TelegramSendTarget?
            if dst.kind == "telegram" {
                guard let route = try await resolve(dst, path: ""), route.media == nil, !route.topics, let folder = route.folder else {
                    throw EngineFailure(code: "unsupported", message: "Choose a Telegram chat or topic to receive the file.", data: nil)
                }
                sendTarget = try await TelegramSendTarget(request: request, folder: folder) {
                    try await self.telegramService(dst)
                }
            }
            try checkJob(id)
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("WharfTelegramTransfers", isDirectory: true)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            if !cleanedInterruptedStaging {
                cleanedInterruptedStaging = true
                for stale in try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) {
                    try FileManager.default.removeItem(at: stale)
                }
            }
            let available = try temporary.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            guard let available, size <= max(0, available - (16 << 20)) else {
                throw EngineFailure(code: "disk-full", message: "There isn't enough free space to stage this file. Free some space and try again.", data: nil)
            }
            let directory = temporary.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            staging = directory
            var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
            var mutableDirectory = directory
            try mutableDirectory.setResourceValues(excluded)
            // Never use the Telegram filename as a staging path. A known
            // audio suffix helps the local verifier recognize its container.
            var staged = directory.appendingPathComponent("payload")
            if request.telegramMusicDownload != nil {
                let ext = (originalName as NSString).pathExtension.lowercased()
                if ViewerRouter.audioExtensions.contains(ext) { staged.appendPathExtension(ext) }
            }
            jobs[id]?.data.state = "copying"; jobs[id]?.data.total = size; jobs[id]?.data.hasTotal = true
            let local = EngineSpec(kind: "local", root: directory.path)
            var recording: LocalTransferVersion?
            if let music = request.telegramMusicDownload {
                guard let sourceItem, let sourceService else { throw notFound }
                recording = try await music.stage(sourceItem, using: sourceService, at: staged) { offset in
                    try await self.downloadProgress(offset, id: id)
                }
            } else if let sourceItem, let sourceService {
                guard FileManager.default.createFile(atPath: staged.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let handle = try FileHandle(forWritingTo: staged)
                do {
                    var offset: Int64 = 0
                    while offset < size {
                        try checkJob(id)
                        let length = Int(min(Int64(TelegramRangeServer.chunkSize), size - offset))
                        let bytes = try await sourceService.read(sourceItem.id, offset: offset, length: length, purpose: .export,
                                                                expectedAccountID: request.telegramBrowseSession?.ownerID)
                        guard !bytes.isEmpty, bytes.count <= length else { throw TelegramError.mediaUnavailable }
                        try handle.write(contentsOf: bytes)
                        offset += Int64(bytes.count)
                        jobs[id]?.data.bytes = offset
                    }
                    try handle.synchronize(); try handle.close()
                } catch { try? handle.close(); throw error }
            } else {
                try await goStage(Self.uploadStagingRequest(request, into: local), id: id, isStaging: true)
            }
            try checkJob(id)
            let attributes = try FileManager.default.attributesOfItem(atPath: staged.path)
            guard (attributes[.size] as? NSNumber)?.int64Value == size else { throw TelegramError.mediaUnavailable }
            if let music = request.telegramMusicDownload {
                guard let recording, let sourceService else { throw notFound }
                let installed = try await music.publish(staged, version: recording, using: sourceService)
                jobs[id]?.data.telegramDownloadIdentity = installed
                jobs[id]?.data.destinationExists = true
                jobs[id]?.data.destinationBytes = size
            } else if let sendTarget {
                // Telegram sends new messages. Never emulate replacement or
                // retry a send whose outcome is unknown.
                let name = destinationPath.hasPrefix("tg1-") || destinationPath.contains("/tg1-") ? originalName : destinationPath
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
                    throw EngineFailure(code: "other", message: "Choose a valid filename for this Telegram message.", data: nil)
                }
                jobs[id]?.data.bytes = 0
                let sent = try await sendTarget.send(staged, name: name, mimeType: mimeType) { progress in
                    Task { await self.uploadProgress(progress, id: id) }
                }
                // A returned item means Telegram confirmed this message,
                // including when cancellation raced with the confirmation.
                jobs[id]?.data.destinationExists = true
                jobs[id]?.data.destinationBytes = sent.size
                jobs[id]?.data.newNames = [sent.fileName]
                jobs[id]?.data.bytes = size
            } else {
                let target = Self.copyDestinationPath(request.dstPath, originalName: originalName)
                try await goStage(EngineRequest(op: "transferStart", action: "copy", src: local, dst: dst,
                                                srcPath: "payload", dstPath: target, replace: request.replace), id: id)
            }
            jobs[id]?.data.state = "completed"
            jobs[id]?.data.sourcePresent = true
            jobs[id]?.data.code = nil; jobs[id]?.data.error = nil
        } catch {
            let sending = request.dst?.kind == "telegram"
            let failure = sending ? Self.sendFailure(error) : Self.failure(error)
            if failure.code == "protected", let music = request.telegramMusicDownload {
                await music.source.retireProtected()
            }
            let unknown = failure.code == "send-unconfirmed"
            jobs[id]?.data.state = failure.code == "canceled" && !unknown ? "canceled" : "failed"
            jobs[id]?.data.code = unknown ? "send-unconfirmed" : failure.code
            jobs[id]?.data.error = unknown ? TelegramError.sendUnconfirmed.localizedDescription : failure.message
            jobs[id]?.data.sourcePresent = true
            if sending { jobs[id]?.data.destinationExists = failure.data?.destinationExists }
            else if unknown { jobs[id]?.data.destinationExists = nil }
        }
        // goStage waits for cancellation to finish before returning; the Go
        // worker cannot still be writing into a directory removed here.
        if let staging, jobs[id]?.retainStaging != true {
            do { try FileManager.default.removeItem(at: staging) }
            catch {
                jobs[id]?.data.leftover = staging.lastPathComponent
                if jobs[id]?.data.error?.isEmpty != false { jobs[id]?.data.error = "A temporary transfer file couldn't be removed. Wharf will try again when it restarts." }
            }
        }
        jobs[id]?.task = nil
        jobs[id]?.goID = nil
    }

    private func downloadProgress(_ offset: Int64, id: String) throws {
        try checkJob(id)
        jobs[id]?.data.bytes = offset
    }

    func uploadProgress(_ progress: TelegramUploadProgress, id: String) {
        // Read the job before writing: an optional-chained write whose right
        // side reads `jobs` again is a fatal exclusivity conflict.
        guard let job = jobs[id], job.data.state == "copying" else { return }
        jobs[id]?.data.bytes = max(job.data.bytes ?? 0, progress.sentBytes)
    }

    /// Tests only: registers a transfer without starting it.
    func addJob(_ data: EngineData, id: String) { jobs[id] = Job(connectionIDs: [], data: data) }

    private func goStage(_ request: EngineRequest, id: String, isStaging: Bool = false) async throws {
        try checkJob(id)
        let response = try await EngineClient.callGo(request)
        guard let goID = response.data?.id else { throw notFound }
        jobs[id]?.goID = goID
        // Cancel may arrive while transferStart is running on the Go queue.
        var cancellationSent = false
        while true {
            if Task.isCancelled || jobs[id]?.canceled == true {
                if !cancellationSent {
                    _ = try? await EngineClient.callGo(EngineRequest(op: "transferCancel", id: goID))
                    cancellationSent = true
                }
            }
            let status: EngineData?
            do {
                status = try await EngineClient.callGo(EngineRequest(op: "transferStatus", id: goID)).data
                guard let state = status?.state,
                      ["waiting", "copying", "moving", "completed", "failed", "canceled"].contains(state) else {
                    throw Self.stagingPollFailure(isStaging: isStaging)
                }
            } catch {
                _ = try? await EngineClient.callGo(EngineRequest(op: "transferCancel", id: goID))
                // If Go's status itself cannot be inspected, leave the staging
                // directory until process restart rather than delete a file
                // an unconfirmed Go worker could still be writing or reading.
                jobs[id]?.retainStaging = true
                jobs[id]?.data.retained = true
                throw Self.stagingPollFailure(isStaging: isStaging)
            }
            if !isStaging {
                jobs[id]?.data.destinationExists = status?.destinationExists
                jobs[id]?.data.destinationBytes = status?.destinationBytes
            }
            if let bytes = status?.bytes { jobs[id]?.data.bytes = bytes }
            switch status?.state {
            case "completed":
                jobs[id]?.goID = nil
                // A confirmed destination copy stands even if cancel raced it.
                // A staged payload is not a send; recheck before proceeding.
                if isStaging { try checkJob(id) }
                return
            case "failed", "canceled":
                jobs[id]?.goID = nil
                if status?.state == "canceled" { throw CancellationError() }
                throw EngineFailure(code: status?.code ?? "other", message: status?.error ?? "Couldn't complete the staged copy.", data: status)
            default: break
            }
            // An unstructured timer remains usable after cancellation, allowing
            // us to await Go's terminal state before deleting local staging.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { continuation.resume() }
            }
        }
    }

    private func cancel(_ id: String) async {
        guard let job = jobs[id], ["waiting", "copying"].contains(job.data.state ?? "") else { return }
        jobs[id]?.canceled = true
        job.task?.cancel()
        if let goID = job.goID { _ = try? await EngineClient.callGo(EngineRequest(op: "transferCancel", id: goID)) }
    }

    func close(connectionID: String) async {
        let connection = UUID(uuidString: connectionID)?.uuidString ?? connectionID
        streamGenerations[connection] = UUID()
        let closing = streams.filter { $0.value.0 == connection }
        for (id, _) in closing { streams.removeValue(forKey: id) }
        for (_, entry) in closing { await entry.1.close() }
        let canceling = jobs.filter { $0.value.connectionIDs.contains(connectionID) && ["waiting", "copying"].contains($0.value.data.state ?? "") }
        for (id, _) in canceling { await cancel(id) }
        for (_, job) in canceling { await job.task?.value }
        names = names.filter { !$0.key.hasPrefix(connectionID.lowercased() + "|") }
    }

    private var notFound: EngineFailure { EngineFailure(code: "notfound", message: "This Telegram item is no longer available.", data: nil) }
    private func success(_ data: EngineData = EngineData()) -> EngineResponse { EngineResponse(ok: true, data: data) }

    nonisolated static func stagingPollFailure(isStaging: Bool) -> EngineFailure {
        // A lost local staging result is not a lost Telegram response.
        if isStaging { return EngineFailure(code: "send-preparation-failed", message: "", data: nil) }
        return EngineFailure(code: "interrupted", message: "Couldn't confirm the staged copy's result. A temporary file was retained; check the destination before retrying.", data: nil)
    }

    /// Staging failures, pre-dispatch cancellations and explicit RPC refusals
    /// prove no delivery. Never copy a staging file's status onto the chat.
    nonisolated static func sendFailure(_ error: Error) -> EngineFailure {
        var result = failure(error)
        if ["send-unconfirmed", "unconfirmed", "interrupted"].contains(result.code) {
            return failure(TelegramUploadFailure.unconfirmed)
        }
        result.data = EngineData(destinationExists: false)
        return result
    }

    nonisolated static func failure(_ error: Error) -> EngineFailure {
        if let failure = error as? EngineFailure { return failure }
        if error is CancellationError { return EngineFailure(code: "canceled", message: "", data: nil) }
        // Only a dispatched send whose outcome is unknown is "send-unconfirmed";
        // definite outcomes report their cause. Never retried here.
        if let upload = error as? TelegramUploadFailure {
            switch upload {
            case let .notDispatched(cause), let .rejected(cause): return failure(cause)
            case .accountNotVerified: return EngineFailure(code: "send-account-unverified", message: "", data: nil)
            case .cancelledBeforeDispatch: return EngineFailure(code: "canceled", message: "", data: nil)
            case .unconfirmed: return EngineFailure(code: "send-unconfirmed", message: TelegramError.sendUnconfirmed.localizedDescription, data: nil)
            }
        }
        if let telegram = error as? TelegramError {
            let code: String
            switch telegram {
            case .protectedContent: code = "protected"
            case .notConfigured, .invalidCredentials: code = "telegram-not-configured"
            case .notSignedIn: code = "auth"
            case .mediaUnavailable: code = "notfound"
            case .sendMediaForbidden: code = "denied"
            case .floodWait: code = "flood-wait"
            case .network: code = "offline"
            case .timeout: code = "timeout"
            case .fileTooLarge: code = "too-large"
            case .sendUnconfirmed: code = "send-unconfirmed"
            default: code = "other"
            }
            return EngineFailure(code: code, message: telegram.localizedDescription, data: nil)
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError {
            return EngineFailure(code: "disk-full", message: "There isn't enough free space to stage this file.", data: nil)
        }
        // Do not forward raw network/TL errors: they can contain server data.
        return EngineFailure(code: "other", message: "Couldn't complete the Telegram operation.", data: nil)
    }
}
