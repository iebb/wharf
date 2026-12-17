import Foundation
import Testing
import TelegramAPI
import MTProtoClientKit
@testable import WharfTelegram

// Exercise the public upload path with a cached, entirely in-memory connection.
// The transport changes the service's owner while the corresponding RPC awaits
// its reply, so no timing, credentials, or live connection are involved.
private extension TelegramService {
    func setOwner(_ id: Int64?, newGeneration: Bool = false) {
        if newGeneration { generation &+= 1 }
        state.account = id.map { TelegramAccount(userID: $0, displayName: "Test") }
    }

    func install(_ probe: UploadProbe) {
        connections[state.primaryDC] = Connection(api: TLClient(transport: probe), disconnect: {
            await probe.disconnected()
        })
    }
}

private enum Scenario: CaseIterable, Sendable {
    case switchedBeforeUpload, missing, zero, negative, duringRefresh, duringPart, duringRetry
    case staleAuthError, newGeneration, cancelled, lostConfirmation, sameOwner
}

private actor UploadProbe: TLClientTransport {
    enum Call: Sendable { case refresh, part, send, disconnect, unexpected }
    private(set) var calls: [Call] = []
    private weak var service: TelegramService?
    let scenario: Scenario

    init(_ service: TelegramService, scenario: Scenario) {
        self.service = service
        self.scenario = scenario
    }

    func disconnected() { calls.append(.disconnect) }

    func send(_ requestBody: Data) async throws -> Data {
        let method = requestBody.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        switch UInt32(littleEndian: method) {
        case 0xe470bcfd: // messages.getPeerDialogs
            calls.append(.refresh)
            if scenario == .duringRefresh || scenario == .staleAuthError { await service?.setOwner(2) }
            if scenario == .staleAuthError { throw MTProtoRPCError(code: 401, message: "SESSION_REVOKED") }
            if scenario == .newGeneration { await service?.setOwner(1, newGeneration: true) }
            if scenario == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            // messages.peerDialogs: no dialogs/messages, one writable basic
            // group with empty photo, no users, and empty updates.state.
            let vector: UInt32 = 0x1cb5c415
            return reply([0x3371c354, vector, 0, vector, 0, vector, 1,
                          0x41cbf256, 0, 7, 0, 0, 0x37c1011c, 2, 0, 1,
                          vector, 0, 0xa56c2a3e, 0, 0, 0, 0, 0])
        case 0xb304a621: // upload.saveFilePart
            calls.append(.part)
            if scenario == .duringPart || scenario == .duringRetry { await service?.setOwner(2) }
            if scenario == .duringRetry { throw MTProtoClientError.timeout }
            return reply([0x997275b5]) // boolTrue
        case 0x0330e77f: // messages.sendMedia
            calls.append(.send)
            if scenario == .lostConfirmation {
                await service?.setOwner(2)
                throw MTProtoClientError.timeout
            }
            return reply([0x9015e101, 0, 42, 1, 1, 0]) // updateShortSentMessage
        default:
            calls.append(.unexpected)
            throw TelegramError.network
        }
    }

    private func reply(_ words: [UInt32]) -> Data {
        words.map { $0.littleEndian }.withUnsafeBytes { Data($0) }
    }
}

@Suite private struct UploadOwnerTests {
    @Test(arguments: [Scenario.switchedBeforeUpload, .duringRefresh, .sameOwner])
    func preflightCannotLookUpAPeerThroughAnotherAccount(_ scenario: Scenario) async throws {
        let service = TelegramService(store: TelegramSessionStore(keychainService: "build.air.wharf.tests", connectionID: UUID().uuidString))
        let probe = UploadProbe(service, scenario: scenario)
        await service.install(probe)
        await service.setOwner(scenario == .switchedBeforeUpload ? 2 : 1)
        do {
            _ = try await service.chat(TelegramPeer(kind: .basicGroup, id: 7), expectedAccountID: 1)
            #expect(scenario == .sameOwner)
        } catch let reason as TelegramUploadFailure {
            #expect(scenario != .sameOwner)
            #expect(reason == .accountNotVerified)
        }
        let calls = await probe.calls
        #expect(calls == (scenario == .switchedBeforeUpload ? [] : [.refresh]))
    }

    @Test(arguments: Scenario.allCases)
    func confirmedOwnerIsPinnedThroughDispatch(_ scenario: Scenario) async throws {
        let service = TelegramService(store: TelegramSessionStore(keychainService: "build.air.wharf.tests", connectionID: UUID().uuidString))
        let probe = UploadProbe(service, scenario: scenario)
        await service.install(probe)
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 7))
        let confirmed: Int64 = scenario == .zero ? 0 : scenario == .negative ? -1 : 1
        await service.setOwner(confirmed)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        if scenario == .switchedBeforeUpload { await service.setOwner(2) }
        if scenario == .missing { await service.setOwner(nil) }

        // Isolate intentional task cancellation from the test itself.
        let task = Task {
            try await service.upload(file, fileName: "test.bin", mimeType: "application/octet-stream",
                                     to: folder, expectedAccountID: confirmed, progress: { _ in })
        }
        var failure: TelegramUploadFailure?
        do {
            let item = try await task.value
            #expect(item.id.messageID == 42)
        } catch let error as TelegramUploadFailure { failure = error }

        let calls = await probe.calls
        switch scenario {
        case .sameOwner:
            #expect(failure == nil)
            #expect(calls == [.refresh, .part, .send])
        case .lostConfirmation:
            #expect(failure == .unconfirmed)
            #expect(calls == [.refresh, .part, .send])
        case .cancelled:
            #expect(failure == .cancelledBeforeDispatch)
            #expect(calls == [.refresh])
        default:
            #expect(failure == .accountNotVerified)
            #expect(failure?.wasDispatched == false)
            switch scenario {
            case .duringRefresh, .staleAuthError, .newGeneration: #expect(calls == [.refresh])
            case .duringPart, .duringRetry: #expect(calls == [.refresh, .part])
            default: #expect(calls.isEmpty)
            }
        }
    }
}
