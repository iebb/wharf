import Darwin
import Foundation
import Network
import Testing
@testable import Wharf

struct MusicWiFiTransferTests {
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
