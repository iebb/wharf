// Transport adapted from Telisten (BSD 3-Clause, Copyright (c) 2026 Kitta Ltd).
// See LICENSE-Telisten.
import Foundation
import Network
import Synchronization
import TelegramAPI
import MTProtoClientKit
import NIOMTProtoEncryption
import TLCoding

/// One automatic music export, never a change to the service's playback policy.
/// Keep all verification and export reads in this task, not detached tasks.
public enum TelegramMusicWiFi {
    @TaskLocal static var current: MusicWiFiScope?
    static var isActive: Bool { current != nil }

    @MainActor public static func perform<T: Sendable>(_ operation: @MainActor () async throws -> T) async throws -> T {
        guard !isActive else { throw TelegramError.network }
        let scope = MusicWiFiScope()
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let value = try await $current.withValue(scope) { try await operation() }
                // Once an atomic publication won the race, a route change
                // during connection teardown can't undo the on-disk copy.
                if !scope.publishing {
                    try Task.checkCancellation()
                    guard scope.active else { throw TelegramError.network }
                }
                await scope.finish()
                return value
            } catch {
                scope.cancel()
                await scope.finish()
                throw error
            }
        } onCancel: { scope.cancel() }
    }

    /// Call inside the rendition's exclusive commit, just before the final
    /// synchronous store write. No networking or further awaits are allowed.
    public static func beginPublication() throws {
        guard let current else { throw TelegramError.network }
        try current.beginPublication()
    }

    static func parameters() -> NWParameters {
        let parameters = NWParameters.tcp
        let privacy = NWParameters.PrivacyContext(description: "Music export")
        privacy.disableLogging()
        parameters.setPrivacyContext(privacy)
        parameters.requiredInterfaceType = .wifi
        parameters.prohibitedInterfaceTypes = [.cellular, .loopback, .wiredEthernet, .other]
        parameters.prohibitExpensivePaths = true
        parameters.prohibitConstrainedPaths = true
        if #available(iOS 26, macOS 26, *) { parameters.allowUltraConstrainedPaths = false }
        parameters.multipathServiceType = .disabled
        parameters.serviceClass = .background
        return parameters
    }

    static func connection(to endpoint: NWEndpoint) -> NWConnection {
        NWConnection(to: endpoint, using: parameters())
    }

    static func allows(status: NWPath.Status?, wifi: Bool, cellular: Bool, expensive: Bool,
                       constrained: Bool, ultraConstrained: Bool = false) -> Bool {
        status == .satisfied && wifi && !cellular && !expensive && !constrained && !ultraConstrained
    }
}

/// Owned by the task, not the reusable connection pool. Also seals inherited
/// task-local values if a child outlives its export. Never call Network under the lock.
final class MusicWiFiScope: Sendable {
    private struct State: Sendable {
        var active = true
        var finishing = false
        var publishing = false
        var login: UUID?
        var wires: [Int32: MusicWiFiWire] = [:]
        var verified: Set<Int32> = []
    }
    private let state = Mutex(State())
    var active: Bool { state.withLock { $0.active } }
    var acceptingRequests: Bool { state.withLock { $0.active && !$0.finishing } }
    var publishing: Bool { state.withLock { $0.publishing } }

    func beginPublication() throws {
        try state.withLock { value in
            try Task.checkCancellation()
            guard value.active, !value.finishing else { throw TelegramError.network }
            value.finishing = true
            value.publishing = true
        }
    }

    func verifiedWire(_ dc: Int32, login: UUID) throws -> MusicWiFiWire? {
        try state.withLock { value in
            guard value.active, !value.finishing, value.login == nil || value.login == login else { throw TelegramError.network }
            value.login = login
            guard let wire = value.wires[dc] else { return nil }
            guard value.verified.contains(dc) else { throw TelegramError.network }
            return wire
        }
    }

    func register(_ wire: MusicWiFiWire, dc: Int32) throws {
        try state.withLock { value in
            guard value.active, !value.finishing, value.wires[dc] == nil else { throw TelegramError.network }
            value.wires[dc] = wire
        }
    }

    func markVerified(_ dc: Int32) throws {
        try state.withLock { value in
            guard value.active, !value.finishing else { throw TelegramError.network }
            value.verified.insert(dc)
        }
    }

    func cancel(ifUsing dc: Int32? = nil) {
        let wires = state.withLock { value -> [MusicWiFiWire] in
            guard value.active, dc.map({ value.wires[$0] != nil }) ?? true else { return [] }
            value.active = false
            return Array(value.wires.values)
        }
        for wire in wires { wire.abort() }
    }

    func finish() async {
        let wires = state.withLock { value in
            value.finishing = true
            return Array(value.wires.values)
        }
        for wire in wires where active { await wire.prepareDisconnect() }
        state.withLock { $0.active = false; $0.wires.removeAll() }
        for wire in wires { await wire.disconnect() }
    }
}

public actor TelegramService {
    static let layer: Int32 = 225
    static let rsaModuli = [
        "e8bb3305c0b52c6cf2afdf7637313489e63e05268e5badb601af417786472e5f93b85438968e20e6729a301c0afc121bf7151f834436f7fda680847a66bf64accec78ee21c0b316f0edafe2f41908da7bd1f4a5107638eeb67040ace472a14f90d9f7c2b7def99688ba3073adb5750bb02964902a359fe745d8170e36876d4fd8a5d41b2a76cbff9a13267eb9580b2d06d10357448d20d9da2191cb5d8c93982961cdfdeda629e37f1fb09a0722027696032fe61ed663db7a37f6f263d370f69db53a0dc0a1748bdaaff6209d5645485e6e001d1953255757e4b8e42813347b11da6ab500fd0ace7e6dfa3736199ccaf9397ed0745a427dcfa6cd67bcb1acff3",
        "c8c11d635691fac091dd9489aedced2932aa8a0bcefef05fa800892d9b52ed03200865c9e97211cb2ee6c7ae96d3fb0e15aeffd66019b44a08a240cfdd2868a85e1f54d6fa5deaa041f6941ddf302690d61dc476385c2fa655142353cb4e4b59f6e5b6584db76fe8b1370263246c010c93d011014113ebdf987d093f9d37c2be48352d69a1683f8f6e6c2167983c761e3ab169fde5daaa12123fa1beab621e4da5935e9c198f82f35eae583a99386d8110ea6bd1abb0f568759f62694419ea5f69847c43462abef858b4cb5edc84e7b9226cd7bd7e183aa974a712c079dde85b9dc063b8a5c08e8f859c0ee5dcd824c7807f20153361a7f63cfd2a433a1be7f5"
    ]

    struct Transport: TLClientTransport {
        let client: MTProtoClient
        func send(_ body: Data) async throws -> Data { try await client.invokeRaw(body) }
    }
    struct Connection: Sendable {
        let api: TLClient
        let disconnect: @Sendable () async throws -> Void
    }
    struct Endpoint: Sendable { var host: String; var port: Int }
    static let seeds: [Int32: Endpoint] = [
        1: Endpoint(host: "149.154.175.53", port: 443),
        2: Endpoint(host: "149.154.167.51", port: 443),
        3: Endpoint(host: "149.154.175.100", port: 443),
        4: Endpoint(host: "149.154.167.91", port: 443),
        5: Endpoint(host: "91.108.56.130", port: 443)
    ]
    /// A live account was rejected, not a setup error or voluntary logout.
    /// Consumers must still verify this is their active service and login.
    public struct Revocation: Sendable {
        public static let notification = Notification.Name("WharfTelegram.SessionRevoked")
        public let source: TelegramService
        public let connection: UUID
        public let owner: Int64
    }

    /// Positive no-forwards evidence only. No access hash, topic, document or
    /// file reference: a message restriction covers all of its projections.
    public struct ContentRestriction: Sendable {
        public static let notification = Notification.Name("WharfTelegram.ContentRestricted")
        public let connection: UUID
        public let owner: Int64
        public let peerKind: TelegramPeer.Kind
        public let peerID: Int64
        public let messageID: Int32?
        fileprivate let session: UUID
    }

    /// The directory session is unique to this service, account and generation.
    public func isCurrent(_ restriction: ContentRestriction) -> Bool {
        restriction.session == chatLists.session && restriction.owner == state.account?.userID
    }

    func restrictExports(_ peer: TelegramPeer, messageID: Int32? = nil) {
        guard peer.id > 0, (messageID ?? 1) > 0, let owner = state.account?.userID, owner > 0 else { return }
        // Fence publication before handing off to the app. A protected
        // preview already has a non-exportable lease; leave it playing.
        let prefix = peer.key + ":"
        let keys = messageID.map { [prefix + String($0)] } ?? musicRenditions.keys.filter { $0.hasPrefix(prefix) }
        var changed = false
        for key in keys {
            guard let token = musicRenditions[key]?.value, token.canExport else { continue }
            token.invalidate(notify: false)
            musicRenditions[key] = nil
            changed = true
        }
        if changed { NotificationCenter.default.post(name: TelegramAudioRendition.invalidated, object: nil) }
        guard let connection = UUID(uuidString: keychain.config.connectionID) else { return }
        NotificationCenter.default.post(name: ContentRestriction.notification,
            object: ContentRestriction(connection: connection, owner: owner, peerKind: peer.kind,
                                       peerID: peer.id, messageID: messageID, session: chatLists.session))
    }

    // A login change must also terminate an in-flight automatic read.
    private weak var musicWiFi: MusicWiFiScope?
    let keychain: SessionKeychain
    var credentials: TelegramAPICredentials?
    var state: SessionKeychain.Snapshot {
        didSet {
            if oldValue.primaryDC != state.primaryDC { musicWiFi?.cancel() }
            if oldValue.account?.userID != state.account?.userID { invalidateChatLists(); invalidateMusic() }
        }
    }
    var generation: UInt64 = 0 {
        didSet { if oldValue != generation { invalidateChatLists(); invalidateMusic() } }
    }
    // Reference-cache eviction must not revoke a still-open song. Keep only
    // weak links to leases held by references, visible rows and playback.
    struct MusicLease { weak var value: TelegramAudioRendition? }
    var musicRenditions: [String: MusicLease] = [:]

    private func invalidateMusic() {
        let live = musicRenditions.values.compactMap(\.value)
        for token in live { token.invalidate(notify: false) }
        musicRenditions.removeAll()
        mediaCache = mediaCache.filter { $0.value.item.audio == nil }
        if !live.isEmpty { NotificationCenter.default.post(name: TelegramAudioRendition.invalidated, object: nil) }
    }
    var connections: [Int32: Connection] = [:]
    var connecting: [Int32: Task<Connection, Error>] = [:]
    var endpoints: [Int32: [Endpoint]] = [:]
    var authorized: Set<Int32> = []
    var phoneNumber = ""
    var phoneCodeHash = ""
    var emailCode = false
    var chatCache: [String: TelegramChat] = [:]
    var chatLists = ChatListCache()

    private func invalidateChatLists() {
        musicWiFi?.cancel()
        chatLists.cancelRequests()
        chatLists = ChatListCache()
        chatCache.removeAll()
    }

    var mediaCache: [TelegramMediaID: MediaReference] = [:]
    var namedItems: [TelegramFolder: [String: TelegramMediaID]] = [:]

    public init(store: TelegramSessionStore) {
        keychain = SessionKeychain(store)
        state = keychain.snapshot()
    }

    public func configure(_ credentials: TelegramAPICredentials) throws {
        guard credentials.apiID > 0, credentials.apiHash.count == 32,
              credentials.apiHash.allSatisfy({ $0.isHexDigit }) else { throw TelegramError.invalidCredentials }
        self.credentials = credentials
    }

    /// Offline-safe cached state. Use restoreSession to verify with Telegram;
    /// network failures retain keys and are errors rather than a false sign-out.
    public func authorizationState() async -> TelegramAuthorizationState {
        guard credentials != nil else { return .notConfigured }
        return state.account.map(TelegramAuthorizationState.signedIn) ?? .signedOut
    }

    @discardableResult
    public func restoreSession() async throws -> TelegramAccount {
        try await perform {
            let epoch = self.generation
            guard let current = self.state.account else { throw TelegramError.notSignedIn }
            if let scope = TelegramMusicWiFi.current {
                // Every new Wi-Fi wire verifies inputUserSelf before use. Do
                // not replace or persist the regular account in this scope.
                let owner = UploadOwner(accountID: current.userID, generation: epoch)
                _ = try await self.musicAPI(self.state.primaryDC, owner: owner, scope: scope)
                return current
            }
            let api = try await self.primary()
            let users = try await api.users.getUsers(id: [.inputUserSelf(TL.InputUserSelf())])
            try self.check(epoch)
            guard let user = users.first else { throw TelegramError.notSignedIn }
            let account = try self.account(user)
            try self.persistAccount(account, epoch: epoch)
            return account
        }
    }

    func persistAccount(_ account: TelegramAccount, epoch: UInt64) throws {
        try check(epoch)
        var snapshot = state
        snapshot.account = account
        try keychain.saveSnapshot(snapshot)
        state = snapshot
    }

    func check(_ expected: UInt64) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    func perform<T: Sendable>(checkAfter: Bool = true, uploadOwner: UploadOwner? = nil,
                              _ operation: () async throws -> T) async throws -> T {
        let epoch = generation
        do {
            let result = try await operation()
            if checkAfter { try check(epoch) }
            if TelegramMusicWiFi.current?.active == false { throw TelegramError.network }
            return result
        } catch {
            // Even a failed await can resume under another account. Never
            // apply the old upload's authentication errors to that session.
            if let uploadOwner, error is TelegramUploadFailure || !isCurrent(uploadOwner) {
                throw TelegramUploadFailure.accountNotVerified
            }
            let mapped = TelegramError.map(error)
            if let scope = TelegramMusicWiFi.current {
                scope.cancel()
                // A rejected secondary session isn't evidence of a playback
                // logout. Don't signal one to the app or clear the Keychain.
                if mapped as? TelegramError == .notSignedIn || (error as? MTProtoRPCError)?.code == 401 {
                    throw TelegramError.network
                }
                if mapped as? TelegramError != .protectedContent { try Task.checkCancellation() }
            } else if mapped as? TelegramError == .notSignedIn, epoch == generation {
                try? await forgetSession(revoked: true)
            }
            throw mapped
        }
    }

    /// Reuse the same guarded login boundary as sends, including failure
    /// paths: an old 401 must not remove a replacement session's keys.
    func performRead<T: Sendable>(accountID: Int64?, media: TelegramMediaID? = nil,
                                  _ operation: (UploadOwner?) async throws -> T) async throws -> T {
        let owner = (accountID ?? state.account?.userID).map { UploadOwner(accountID: $0, generation: generation) }
        do {
            return try await perform(uploadOwner: owner) {
                if let owner { try self.checkUpload(owner) }
                let value: T
                do { value = try await operation(owner) }
                catch let rpc as MTProtoRPCError where rpc.message == "CHAT_FORWARDS_RESTRICTED" {
                    // A file refusal alone doesn't establish peer-wide protection.
                    if let media, let owner, self.isCurrent(owner) {
                        self.restrictExports(media.folder.peer, messageID: media.messageID)
                    }
                    throw rpc
                }
                if let owner { try self.checkUpload(owner) }
                return value
            }
        } catch TelegramUploadFailure.accountNotVerified {
            throw CancellationError()
        }
    }

    func primary(uploadOwner: UploadOwner? = nil) async throws -> TLClient {
        if let scope = TelegramMusicWiFi.current {
            return try await musicAPI(state.primaryDC, owner: uploadOwner, scope: scope)
        }
        if let uploadOwner { try checkUpload(uploadOwner) }
        guard state.account != nil else { throw TelegramError.notSignedIn }
        let epoch = generation
        let api = try await connection(state.primaryDC, uploadOwner: uploadOwner).api
        if let uploadOwner { try checkUpload(uploadOwner) }
        try check(epoch)
        return api
    }

    func connection(_ dc: Int32, uploadOwner: UploadOwner? = nil) async throws -> Connection {
        // No direct login or pooled transport from an automatic export.
        guard !TelegramMusicWiFi.isActive else { throw TelegramError.network }
        if let uploadOwner { try checkUpload(uploadOwner) }
        if let cached = connections[dc] { return cached }
        if let pending = connecting[dc] { return try await pending.value }
        guard let credentials else { throw TelegramError.notConfigured }
        guard let fallback = Self.seeds[dc] else { throw TelegramError.network }
        let epoch = generation
        let store = keychain
        let saveEpoch = store.epoch()
        let resume = store.session(dc)
        let candidates = endpoints[dc] ?? [fallback]
        let task = Task<Connection, Error> {
            var lastError: Error = TelegramError.network
            for endpoint in candidates {
                for modulus in Self.rsaModuli {
                    if let uploadOwner { try self.checkUpload(uploadOwner) }
                    try Task.checkCancellation()
                    guard let rsa = RSAPublicKey(modulusHex: modulus, publicExponentHex: "010001") else { continue }
                    let client = MTProtoClient(host: endpoint.host, port: endpoint.port,
                        configuration: MTProtoClientConfiguration(
                            rsaPublicKey: rsa, dcID: dc, resumeSession: resume,
                            requestTimeout: .seconds(45), connectTimeout: .seconds(30),
                            onSessionEstablished: { keys in store.saveSession(keys, dc: dc, epoch: saveEpoch) }
                        ))
                    do {
                        try await client.connect()
                        if let uploadOwner { try self.checkUpload(uploadOwner) }
                        let config = try await client.invoke(TL.InvokeWithLayer(layer: Self.layer, query: TL.InitConnection(
                            apiId: credentials.apiID, deviceModel: "Wharf", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                            appVersion: "1.0", systemLangCode: Locale.current.language.languageCode?.identifier ?? "en",
                            langPack: "", langCode: Locale.current.language.languageCode?.identifier ?? "en", query: TL.Help.GetConfig())))
                        if let uploadOwner { try self.checkUpload(uploadOwner) }
                        try self.check(epoch)
                        for option in config.dcOptions where !option.ipv6 && !option.cdn && !option.mediaOnly && !option.tcpoOnly {
                            let endpoint = Endpoint(host: option.ipAddress, port: Int(option.port))
                            if self.endpoints[option.id]?.contains(where: { $0.host == endpoint.host && $0.port == endpoint.port }) != true {
                                self.endpoints[option.id, default: []].append(endpoint)
                            }
                        }
                        return Connection(api: TLClient(transport: Transport(client: client)), disconnect: { try await client.disconnect() })
                    } catch {
                        try? await client.disconnect()
                        if error is CancellationError || error is TelegramUploadFailure { throw error }
                        lastError = error
                        if resume != nil { throw error } // Never destroy a session because the network is down.
                    }
                }
            }
            throw lastError
        }
        connecting[dc] = task
        do {
            let value = try await task.value
            guard generation == epoch, uploadOwner.map({ isCurrent($0) }) ?? true else {
                try? await value.disconnect()
                throw CancellationError()
            }
            // Cache the shared connection even if this individual caller was
            // cancelled. Other readers may still need it; dropping it here
            // would orphan a connected channel.
            connections[dc] = value
            connecting[dc] = nil
            try Task.checkCancellation()
            return value
        } catch {
            if generation == epoch { connecting[dc] = nil }
            throw error
        }
    }

    /// Resume only a DC that this exact login already uses. No pooled RPC,
    /// auth export/import, endpoint retry, or persistence from the Wi-Fi wire.
    private func musicAPI(_ dc: Int32, owner: UploadOwner?, scope: MusicWiFiScope) async throws -> TLClient {
        guard let owner else { throw TelegramError.network }
        try checkUpload(owner)
        if let other = musicWiFi, other !== scope, other.active { throw TelegramError.network }
        guard connections[dc] != nil, dc == state.primaryDC || authorized.contains(dc) else { throw TelegramError.network }
        let login = chatLists.session
        if let wire = try scope.verifiedWire(dc, login: login) { return TLClient(transport: wire) }

        let snapshot = keychain.snapshot()
        guard snapshot.account?.userID == owner.accountID, snapshot.primaryDC == state.primaryDC,
              let resume = keychain.session(dc), resume.expiresAt == 0,
              let apiID = credentials?.apiID, let seed = Self.seeds[dc],
              let rsa = RSAPublicKey(modulusHex: Self.rsaModuli[0], publicExponentHex: "010001") else {
            throw TelegramError.network
        }
        let endpoint = endpoints[dc]?.first ?? seed
        guard let address = IPv4Address(endpoint.host), !address.isLoopback,
              let number = UInt16(exactly: endpoint.port), number > 0,
              let port = NWEndpoint.Port(rawValue: number) else { throw TelegramError.network }
        let wire = try MusicWiFiWire(address: address, port: port, scope: scope,
            configuration: MTProtoClientConfiguration(rsaPublicKey: rsa, dcID: dc, resumeSession: resume,
                pingInterval: nil, requestTimeout: .seconds(30), connectTimeout: .seconds(15)))
        musicWiFi = scope
        try scope.register(wire, dc: dc)
        try await wire.open()
        try checkUpload(owner)

        // Verify this DC's own user *before* sending any peer, message or
        // document reference. Never adopt the result as a different account.
        let api = TLClient(transport: wire)
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        let users = try await api.invoke(TL.InvokeWithLayer(layer: Self.layer, query: TL.InitConnection(
            apiId: apiID, deviceModel: "Wharf", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            appVersion: "1.0", systemLangCode: language, langPack: "", langCode: language,
            query: TL.Users.GetUsers(id: [.inputUserSelf(TL.InputUserSelf())]))))
        try checkUpload(owner)
        guard login == chatLists.session, users.count == 1, case let .user(user) = users[0],
              user.self_, !user.min, !user.deleted, user.id == owner.accountID else { throw TelegramError.network }
        try scope.markVerified(dc)
        return api
    }

    func fileConnection(_ dc: Int32, owner: UploadOwner? = nil) async throws -> TLClient {
        if let scope = TelegramMusicWiFi.current {
            return try await musicAPI(dc, owner: owner, scope: scope)
        }
        let epoch = generation
        let target = try await connection(dc, uploadOwner: owner)
        if let owner { try checkUpload(owner) }
        guard state.account != nil else { throw TelegramError.notSignedIn }
        if dc == state.primaryDC || authorized.contains(dc) { return target.api }
        let source = try await primary(uploadOwner: owner)
        if let owner { try checkUpload(owner) }
        let exported = try await source.auth.exportAuthorization(dcId: dc)
        if let owner { try checkUpload(owner) }
        _ = try await target.api.auth.importAuthorization(id: exported.id, bytes: exported.bytes)
        if let owner { try checkUpload(owner) }
        try check(epoch)
        authorized.insert(dc)
        return target.api
    }

    func invalidateConnection(_ dc: Int32) async {
        guard !TelegramMusicWiFi.isActive else { return }
        musicWiFi?.cancel(ifUsing: dc)
        let old = connections.removeValue(forKey: dc)
        authorized.remove(dc)
        try? await old?.disconnect()
    }

    static func migration(_ message: String) -> Int32? {
        for prefix in ["PHONE_MIGRATE_", "NETWORK_MIGRATE_", "USER_MIGRATE_", "FILE_MIGRATE_"] where message.hasPrefix(prefix) {
            if let dc = Int32(message.dropFirst(prefix.count)), seeds[dc] != nil { return dc }
        }
        return nil
    }

    /// Removes this connection's session locally even if Telegram is offline.
    /// Throws if Keychain deletion failed; callers must not show sign-out success.
    public func logOut() async throws {
        guard !TelegramMusicWiFi.isActive else { throw TelegramError.network }
        if state.account != nil, let api = try? await primary() { _ = try? await api.auth.logOut() }
        try await forgetSession()
    }

    func forgetSession(revoked: Bool = false) async throws {
        let owner = state.account?.userID
        generation &+= 1
        for task in connecting.values { task.cancel() }
        connecting.removeAll()
        let old = Array(connections.values)
        connections.removeAll()
        authorized.removeAll()
        chatCache.removeAll(); mediaCache.removeAll(); namedItems.removeAll()
        phoneNumber = ""; phoneCodeHash = ""
        state = SessionKeychain.Snapshot()
        if revoked, let owner, let connection = UUID(uuidString: keychain.config.connectionID) {
            NotificationCenter.default.post(name: Revocation.notification,
                object: Revocation(source: self, connection: connection, owner: owner))
        }
        try keychain.clear()
        for value in old { try? await value.disconnect() }
    }
}
