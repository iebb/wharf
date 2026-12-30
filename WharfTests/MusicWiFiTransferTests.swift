import Darwin
import Foundation
import Network
import MTProtoClientKit
import TelegramAPI
import TLCoding
import Testing
import os
@testable import Wharf
@testable import WharfTelegram

/// Raw, in-memory Telegram replies at the schema boundary. No network or
/// configured login; exercise the same export validation used on both wires.
actor MusicPermissionReplies: TLClientTransport {
    enum Reply: CaseIterable, Sendable {
        case allowed, omitted, empty, duplicate, missingMedia, missingTags, ttl, voice, round, video, mixedAttributes
        case partialPeer, ambiguousPeer, forbiddenPeer, forbiddenDialog, restrictedPeer, privateDialog, privateChannel, timeout
        case restrictedMessage, restrictedWithMinimalPeer, otherPlatform
    }
    let reply: Reply
    let song: TL.Message
    private(set) var files = 0

    init(_ reply: Reply, song: TL.Message) { self.reply = reply; self.song = song }

    func send(_ data: Data) async throws -> Data {
        let method = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let reason = TL.RestrictionReason(platform: "ios", reason: "fixture", text: "")
        let forbidden = TL.ChatType.channelForbidden(TL.ChannelForbidden(id: 7, accessHash: 9, title: "Fixture"))
        switch UInt32(littleEndian: method) {
        case 0xe470bcfd: // messages.getPeerDialogs
            if reply == .privateDialog { throw MTProtoRPCError(code: 403, message: "CHANNEL_PRIVATE") }
            var channel = TL.Channel(id: 7, accessHash: 9, title: "Fixture", photo: .chatPhotoEmpty(TL.ChatPhotoEmpty()), date: 1)
            if reply == .partialPeer { channel.min = true; channel.noforwards = true }
            if reply == .restrictedPeer { channel.restricted = true; channel.restrictionReason = [reason] }
            var chats = [TL.ChatType.channel(channel)]
            if reply == .ambiguousPeer { chats.append(forbidden) }
            if reply == .forbiddenDialog { chats = [forbidden] }
            let state = TL.Updates.State(pts: 0, qts: 0, date: 1, seq: 0, unreadCount: 0)
            return try TL.Messages.PeerDialogs(dialogs: [], messages: [], chats: chats, users: [], state: state).tlSerialized()
        case 0xad8c9a23: // channels.getMessages
            if reply == .privateChannel { throw MTProtoRPCError(code: 400, message: "CHANNEL_PRIVATE") }
            if reply == .timeout { throw TelegramError.timeout }
            var message = song
            guard case var .messageMediaDocument(media)? = message.media, case var .document(doc)? = media.document else {
                throw TelegramError.mediaUnavailable
            }
            media.voice = reply == .voice
            media.round = reply == .round
            media.video = reply == .video
            if reply == .mixedAttributes {
                doc.attributes.insert(.documentAttributeAudio(TL.DocumentAttributeAudio(voice: true, duration: 1)), at: 0)
            }
            if reply == .missingTags { doc.attributes = [] }
            media.document = .document(doc)
            if reply == .ttl { media.ttlSeconds = 1 }
            message.media = reply == .missingMedia ? nil : .messageMediaDocument(media)
            var chats = reply == .forbiddenPeer ? [forbidden] : []
            if reply == .restrictedWithMinimalPeer {
                chats = [.channel(TL.Channel(min: true, id: 7, title: "Fixture", photo: .chatPhotoEmpty(TL.ChatPhotoEmpty()), date: 1))]
            }
            if reply == .restrictedMessage || reply == .restrictedWithMinimalPeer { message.restrictionReason = [reason] }
            if reply == .otherPlatform { message.restrictionReason = [TL.RestrictionReason(platform: "other", reason: "fixture", text: "")] }
            var messages = [TL.MessageType.message(message)]
            if reply == .omitted { messages = [] }
            if reply == .empty { messages = [.messageEmpty(TL.MessageEmpty(id: song.id, peerId: song.peerId))] }
            if reply == .duplicate { message.noforwards = true; messages.append(.message(message)) }
            return try TL.Messages.Messages(messages: messages, topics: [], chats: chats, users: []).tlSerialized()
        case 0xbe5335be: // upload.getFile
            files += 1
            return try TL.Upload.File(type: .fileUnknown(TL.Storage.FileUnknown()), mtime: 0, bytes: Data([1])).tlSerialized()
        default: throw TelegramError.network
        }
    }
}

private extension TelegramService {
    func installPermissionReplies(_ replies: MusicPermissionReplies) {
        state.account = TelegramAccount(userID: 42, displayName: "Fixture")
        connections[state.primaryDC] = Connection(api: TLClient(transport: replies), disconnect: {})
    }
}

struct MusicWiFiTransferTests {
    @Test func telegramExportNeedsFullUnrestrictedUsersAndGroups() throws {
        let user = TelegramPeer(kind: .user, id: 7)
        let group = TelegramPeer(kind: .basicGroup, id: 7)
        let reason = TL.RestrictionReason(platform: "all", reason: "fixture", text: "")
        try TelegramService.checkMusicExportPeer(user, chats: [], users: [.user(TL.User(id: 7))])
        for value in [TL.User(min: true, id: 7), TL.User(deleted: true, id: 7), TL.User(restricted: true, id: 7)] {
            #expect(throws: TelegramError.mediaUnavailable) {
                try TelegramService.checkMusicExportPeer(user, chats: [], users: [.user(value)])
            }
        }
        #expect(throws: TelegramError.protectedContent) {
            try TelegramService.checkMusicExportPeer(user, chats: [], users: [.user(TL.User(restricted: true, id: 7, restrictionReason: [reason]))])
        }
        #expect(throws: TelegramError.protectedContent) {
            try TelegramService.checkMusicExportPeer(group, chats: [.chatForbidden(TL.ChatForbidden(id: 7, title: "Fixture"))], users: [])
        }
    }

    @Test(arguments: MusicPermissionReplies.Reply.allCases)
    func telegramExportReplyOnlyRetiresAuthoritativeCurrentLoss(_ reply: MusicPermissionReplies.Reply) async throws {
        let connection = UUID()
        let service = TelegramService(store: .init(keychainService: "build.air.wharf.tests", connectionID: connection.uuidString))
        let peer = TelegramPeer(kind: .channel, id: 7, accessHash: 9)
        let doc = TL.Document(id: 10, accessHash: 1, fileReference: Data([1]), date: 1, mimeType: "audio/mpeg", size: 1,
                              dcId: 2, attributes: [.documentAttributeAudio(TL.DocumentAttributeAudio(duration: 1))])
        let song = TL.Message(id: 11, peerId: .peerChannel(TL.PeerChannel(channelId: 7)), date: 1, message: "",
                              media: .messageMediaDocument(TL.MessageMediaDocument(document: .document(doc))))
        let wire = MusicPermissionReplies(reply, song: song)
        await service.installPermissionReplies(wire)
        var reference = try #require(TelegramService.mapMedia(song, folder: TelegramFolder(peer: peer), protected: false))
        let item = await service.remember(reference)
        let token = try #require(item.audio?.rendition)
        reference.item.id.messageID += 1
        let sibling = await service.remember(reference)
        let events = OSAllocatedUnfairLock(initialState: [TelegramService.ContentRestriction]())
        let observer = NotificationCenter.default.addObserver(forName: TelegramService.ContentRestriction.notification,
                                                              object: nil, queue: nil) { notification in
            guard let event = notification.object as? TelegramService.ContentRestriction, event.connection == connection else { return }
            events.withLock { $0.append(event) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let result = try? await service.read(item.id, offset: 0, length: 1, purpose: .export, expectedAccountID: 42,
                                             expectedAudioRevision: token.revision, rendition: token)
        let fileReads = await wire.files
        #expect(fileReads == (reply == .allowed ? 1 : 0))
        #expect(result == (reply == .allowed ? Data([1]) : nil))
        let peerLoss = reply == .privateChannel || reply == .privateDialog || reply == .forbiddenPeer ||
            reply == .forbiddenDialog || reply == .restrictedPeer
        let loss = peerLoss || reply == .restrictedMessage || reply == .restrictedWithMinimalPeer
        let captured = events.withLock { $0 }
        #expect(captured.count == (loss ? 1 : 0))
        #expect(sibling.audio?.rendition?.isCurrent == !peerLoss)
        #expect(token.isCurrent == !loss)
        if loss {
            let event = try #require(captured.first)
            #expect(event.owner == 42 && event.peerKind == .channel && event.peerID == peer.id)
            #expect(event.messageID == (peerLoss ? nil : item.id.messageID))
            let current = await service.isCurrent(event)
            #expect(current)
        } else {
            let preview = try await service.read(item.id, offset: 0, length: 1, purpose: .preview, expectedAccountID: 42,
                                                 expectedAudioRevision: token.revision, rendition: token)
            #expect(preview == Data([1]))
        }
    }

    @Test func telegramAutomaticExportRequiresAnUnrestrictedWiFiPath() {
        func allows(_ status: NWPath.Status? = .satisfied, wifi: Bool = true, cellular: Bool = false,
                    expensive: Bool = false, lowData: Bool = false, ultra: Bool = false) -> Bool {
            TelegramMusicWiFi.allows(status: status, wifi: wifi, cellular: cellular,
                                     expensive: expensive, constrained: lowData, ultraConstrained: ultra)
        }
        #expect(allows())
        #expect(!allows(nil))
        #expect(!allows(.unsatisfied))
        #expect(!allows(.requiresConnection))
        #expect(!allows(wifi: false))
        #expect(!allows(wifi: false, cellular: true))
        #expect(!allows(cellular: true))
        #expect(!allows(expensive: true))
        #expect(!allows(lowData: true))
        #expect(!allows(ultra: true))
        let scope = MusicWiFiScope()
        scope.cancel()
        #expect(!scope.active)
        #expect(throws: TelegramError.self) { _ = try scope.verifiedWire(1, login: UUID()) }
    }

    @MainActor @Test func telegramScopeNeverChangesIndependentPlaybackOrExplicitTransfers() async throws {
        #expect(!TelegramMusicWiFi.isActive)
        let independent = Task { @MainActor in TelegramMusicWiFi.isActive }
        try await TelegramMusicWiFi.perform {
            #expect(TelegramMusicWiFi.isActive)
            let other = await independent.value
            #expect(!other)
            let child = await Task { TelegramMusicWiFi.isActive }.value
            #expect(child)
        }
        #expect(!TelegramMusicWiFi.isActive)
        do {
            let _: Bool = try await TelegramMusicWiFi.perform { throw CancellationError() }
            Issue.record("Cancellation must escape the export scope")
        } catch is CancellationError {}
        #expect(!TelegramMusicWiFi.isActive)
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Exercise the exact NWConnection factory used for the Telegram datacenter.
    /// Only our in-process IPv4 loopback listener; never send a Telegram request.
    @Test func telegramExportSocketRejectsAReachableNonWiFiDestination() async throws {
        let config = NWParameters.tcp
        config.requiredInterfaceType = .loopback
        config.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let local = try NWListener(using: config)
        let queue = DispatchQueue(label: "WharfTests.LocalOnly")
        let accepted = OSAllocatedUnfairLock(initialState: 0)
        local.newConnectionHandler = { connection in
            accepted.withLock { $0 += 1 }
            connection.cancel()
        }
        let ready = OSAllocatedUnfairLock(initialState: false)
        local.stateUpdateHandler = { state in
            if case .ready = state { ready.withLock { $0 = true } }
        }
        local.start(queue: queue)
        defer { local.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready.withLock({ $0 }) && .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(ready.withLock { $0 })
        let port = try #require(local.port)
        try #require(port.rawValue != 0)
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        let control = NWConnection(to: endpoint, using: .tcp)
        control.start(queue: queue)
        defer { control.cancel() }
        while accepted.withLock({ $0 }) == 0 && .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(accepted.withLock { $0 } == 1)
        let transfer = TelegramMusicWiFi.connection(to: endpoint)
        defer { transfer.forceCancel() }
        let rules = transfer.parameters
        #expect(rules.requiredInterfaceType == .wifi)
        let blocked: [NWInterface.InterfaceType]? = rules.prohibitedInterfaceTypes
        #expect(blocked?.contains(.cellular) == true)
        #expect(blocked?.contains(.loopback) == true)
        #expect(rules.prohibitExpensivePaths && rules.prohibitConstrainedPaths)
        #expect(!rules.allowUltraConstrainedPaths)
        #expect(rules.multipathServiceType == .disabled && rules.serviceClass == .background)
        let decision = OSAllocatedUnfairLock(initialState: Optional<Bool>.none)
        transfer.stateUpdateHandler = { state in
            switch state {
            case .waiting, .failed: decision.withLock { $0 = false }
            case .ready: decision.withLock { $0 = true }
            default: break
            }
        }
        transfer.start(queue: queue)
        let end = ContinuousClock.now + .seconds(5)
        while decision.withLock({ $0 }) == nil && .now < end { try await Task.sleep(for: .milliseconds(20)) }
        #expect(decision.withLock { $0 } == false)
        #expect(accepted.withLock { $0 } == 1)
    }
    #endif

    private static let wire = Data("GET /song HTTP/1.1\r\nHost: music.invalid\r\nIf-Match: \"v1\"\r\nConnection: close\r\n\r\n".utf8)

    @Test func onlyKnownSatisfiedUnmeteredWiFiIsAdmitted() {
        func admits(_ status: NWPath.Status, wifi: Bool = true, cellular: Bool = false,
                    expensive: Bool = false, constrained: Bool = false) -> Bool {
            var gate = MusicWiFiTransfer.PathGate()
            return gate.allows(status: status, usesRequired: wifi, cellular: cellular, expensive: expensive, constrained: constrained)
        }
        var gate = MusicWiFiTransfer.PathGate()
        let unknown = gate.allows(nil, required: .wifi)
        #expect(!unknown)
        #expect(admits(.satisfied))
        #expect(!admits(.requiresConnection))
        #expect(!admits(.unsatisfied))
        #expect(!admits(.satisfied, wifi: false))
        #expect(!admits(.satisfied, wifi: false, cellular: true))
        #expect(!admits(.satisfied, cellular: true))
        #expect(!admits(.satisfied, expensive: true))
        #expect(!admits(.satisfied, constrained: true))
    }

    @Test func lossOrLowDataModeEndsTheAttemptEvenIfWiFiReturns() {
        for lowData in [false, true] {
            var gate = MusicWiFiTransfer.PathGate()
            func check(_ status: NWPath.Status, constrained: Bool = false) -> Bool {
                gate.allows(status: status, usesRequired: true, cellular: false, expensive: false, constrained: constrained)
            }
            #expect(check(.satisfied))
            #expect(!check(lowData ? .satisfied : .unsatisfied, constrained: lowData))
            #expect(!check(.satisfied))
        }
    }

    @Test func loopbackRequiresAnExactInjectedSimulatorEndpoint() {
        func route(_ host: String, _ testPort: UInt16?) -> NWInterface.InterfaceType? {
            MusicWiFiRequest(host: host, port: 20443, request: Self.wire).requiredInterface(loopbackTestPort: testPort)
        }
        #expect(route("music.invalid", nil) == .wifi)
        #expect(route("127.0.0.1", nil) == nil)
        #expect(route("127.0.0.1", 20444) == nil)
        for other in ["localhost", "::1", "127.0.0.2", "127.0.0.1.invalid", "music.invalid"] {
            #expect(route(other, 20443) == nil)
        }
        #if DEBUG && targetEnvironment(simulator)
        #expect(route("127.0.0.1", 20443) == .loopback)
        #else
        #expect(route("127.0.0.1", 20443) == nil)
        #endif
    }

    @Test func goRequestStaysOneConditionalGET() throws {
        let json = #"{"host":"music.invalid","port":443,"request":"\#(Self.wire.base64EncodedString())"}"#
        let request = try JSONDecoder().decode(MusicWiFiRequest.self, from: Data(json.utf8))
        #expect(request.request == Self.wire)
        #expect(request.isSingleGET)
        for invalid in [Self.wire + Self.wire, Data("GET / HTTP/1.1\r\nConnection: close\r\n\r\n".utf8),
                        Data("GET / HTTP/1.1\r\nIf-Match: \"v1\"\r\n\r\n".utf8)] {
            #expect(!MusicWiFiRequest(host: request.host, port: request.port, request: invalid).isSingleGET)
        }
    }

    @Test func splitDelimiterAndCoalescedBodyValidateInOrder() {
        let headers = Data("HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\n".utf8)
        var response = MusicWiFiTransfer.Response(expected: 64)
        var validated = [Data]()
        func consume(_ chunk: Data) -> Data? {
            response.payload(chunk, validateHeaders: { validated.append($0); return $0 == headers },
                             validateChunk: { validated.append($0); return !$0.isEmpty })
        }
        let first = Data([0, 255, 10])
        let rest = Data(repeating: 42, count: 61)
        #expect(consume(headers.dropLast()) == Data())
        #expect(validated.isEmpty)
        #expect(consume(Data([10]) + first) == first)
        #expect(response.received == 3)
        #expect(!response.exact)
        #expect(response.maximumLength == 61)
        #expect(consume(rest) == rest)
        #expect(response.exact)
        #expect(response.maximumLength == 1)
        #expect(consume(Data()) == Data())
        #expect(consume(Data([1])) == nil)
        #expect(validated == [headers, first, rest])
    }

    @Test func invalidHeadersOrConflictingEvidenceNeverYieldPayload() {
        for headersOK in [false, true] {
            var response = MusicWiFiTransfer.Response(expected: 64)
            var chunks = [Data]()
            let result = response.payload(Data("HTTP/1.1 200 OK\r\n\r\nabc".utf8), validateHeaders: { _ in headersOK },
                                          validateChunk: { chunks.append($0); return false })
            #expect(result == nil)
            #expect(response.received == 0)
            #expect(chunks == (headersOK ? [Data("abc".utf8)] : []))
        }
    }

    @Test func headerAndReceiveBounds() {
        let cap = 32 * 1024
        var tooLong = MusicWiFiTransfer.Response(expected: 100_000)
        #expect(tooLong.maximumLength == cap)
        let rejected = tooLong.payload(Data(repeating: 65, count: cap), validateHeaders: { _ in true }, validateChunk: { _ in true })
        #expect(rejected == nil)
        var exact = MusicWiFiTransfer.Response(expected: 100_000)
        let headers = Data(repeating: 65, count: cap - 4) + Data("\r\n\r\n".utf8)
        let accepted = exact.payload(headers, validateHeaders: { $0 == headers }, validateChunk: { _ in false })
        #expect(accepted == Data())
        #expect(exact.maximumLength == 64 * 1024)
    }

    @Test func cancellationWinsEvenBeforeSetupStarts() async {
        let attempt = MusicWiFiTransfer.Attempt()
        attempt.finish(nil)
        let result: String? = await withCheckedContinuation { waiter in
            let accepted = attempt.install(waiter)
            #expect(!accepted)
        }
        #expect(result == nil)
        let setup = attempt.retainDriver { _ in Issue.record("No driver registered") }
        #expect(!setup)
        #expect(!attempt.live)
    }

    @Test func terminalHandoffWaitsOnlyForBorrowedFile() async {
        let attempt = MusicWiFiTransfer.Attempt()
        let result: String? = await withCheckedContinuation { waiter in
            let installed = attempt.install(waiter)
            #expect(installed)
            var writes = 0
            let accepted = attempt.perform {
                writes += 1
                attempt.finish(nil) // interruption while pwrite owns the descriptor
                attempt.finish("late")
                let nested = attempt.perform { writes += 1; return true }
                #expect(!nested)
                return true
            }
            #expect(!accepted)
            #expect(writes == 1)
        }
        #expect(result == nil)
        let late = attempt.perform { Issue.record("The fd may have been reused"); return true }
        #expect(!late)
    }

    @Test func networkCleanupCannotHoldTheNextWriter() async {
        let attempt = MusicWiFiTransfer.Attempt()
        let cleanup = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let result: String? = await withCheckedContinuation { waiter in
            let installed = attempt.install(waiter)
            #expect(installed)
            let retained = attempt.retainDriver { success in
                #expect(!success)
                // Bound this simulated delay even if the implementation regresses.
                let signal = cleanup.wait(timeout: .now() + 3)
                #expect(signal == .success)
                done.signal()
            }
            #expect(retained)
            attempt.finish(nil)
            attempt.finish("late")
        }
        #expect(result == nil)
        let next = MusicWiFiTransfer.Attempt()
        let digest: String? = await withCheckedContinuation { waiter in
            let installed = next.install(waiter)
            #expect(installed)
            let wrote = next.perform { true }
            #expect(wrote)
            next.finish("verified")
            next.finish(nil)
        }
        #expect(digest == "verified")
        cleanup.signal()
        let finished: Bool = await withCheckedContinuation { waiter in
            DispatchQueue.global(qos: .utility).async {
                waiter.resume(returning: done.wait(timeout: .now() + 3) == .success)
            }
        }
        #expect(finished)
    }

    @Test(arguments: [false, true]) func deniedAndPrecancelledAttemptsConsumeStage(preCancelled: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { try? FileManager.default.removeItem(at: url) }
        var initial = stat()
        try #require(fstat(fd, &initial) == 0)
        let request = MusicWiFiRequest(host: "music.invalid", port: 443, request: Self.wire)
        let result = await Task {
            if preCancelled { withUnsafeCurrentTask { $0?.cancel() } }
            return await MusicWiFiTransfer.receive(request, expected: 3, descriptor: fd, allowed: {
                if preCancelled { Issue.record("Cancellation should precede admission") }
                return false
            }, validateHeaders: { _ in Issue.record("No headers expected"); return false },
               validateChunk: { _ in Issue.record("No payload expected"); return false },
               report: { _ in Issue.record("No progress expected") })
        }.value
        #expect(result == nil)
        // Another test can reuse the number; it must no longer refer to our inode.
        var after = stat()
        let live = fstat(fd, &after) == 0 && after.st_dev == initial.st_dev && after.st_ino == initial.st_ino
        #expect(!live)
        #expect(try Data(contentsOf: url) == Data())
    }
}
