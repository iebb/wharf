#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import Darwin
import Foundation
import Network
import os
import Testing
@testable import Wharf

/// Transport only. The bridge validators require a real interrupted playback session;
/// instead this fixture knows the exact response head and every original media byte.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["WHARF_REPLAY_WIFI_CONTROL"] == "1" &&
                   ProcessInfo.processInfo.environment["WHARF_REPLAY_PHASE"] == "control"), .timeLimit(.minutes(1)))
struct WiFiTransferControlTests {
    private enum Failure: String, Error {
        case environment, credentials, fixture, route, stage, descriptor, transfer, validation, readback, cache, operation
    }

    private struct Evidence: Sendable, Encodable {
        var valid = true
        var headers = 0
        var chunks = 0
        var validated = 0
        var reported: Int64 = 0
    }

    @Test func wholeResponse() async throws {
        do { try await receive() }
        catch {
            let failure = (error as? Failure) ?? .operation
            print("WHARF_CONTROL_FAILURE \(failure.rawValue)")
            throw failure
        }
    }

    private func receive() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let device = env["SIMULATOR_UDID"], UUID(uuidString: device) != nil,
              device.uppercased() == env["WHARF_REPLAY_DEVICE"]?.uppercased(),
              let run = env["WHARF_REPLAY_RUN"], UUID(uuidString: run) != nil,
              let port = UInt16(env["WHARF_REPLAY_PORT"] ?? ""), port > 1024,
              let size = Int64(env["WHARF_REPLAY_EAST_SIZE"] ?? ""), (65537...1048576).contains(size),
              let digest = env["WHARF_REPLAY_EAST"], digest.count == 64, digest.allSatisfy(\.isHexDigit),
              env["WHARF_REPLAY_WIFI"] == nil, env["WHARF_REPLAY_WIFI_HANDOFF"] == nil else { throw Failure.environment }
        guard let path = env["WHARF_REPLAY_AUTH_FILE"], path.hasPrefix("/"),
              URL(fileURLWithPath: path).lastPathComponent == "auth",
              URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent.hasPrefix("wharf-replay-"),
              let password = try? String(contentsOfFile: path, encoding: .utf8),
              password.count == 32, password.allSatisfy(\.isHexDigit) else { throw Failure.credentials }
        let source = URL(fileURLWithPath: path).deletingLastPathComponent().appending(path: "East.m4a")
        let original = try Data(contentsOf: source)
        guard original.count == Int(size),
              SHA256.hash(data: original).map({ String(format: "%02x", $0) }).joined() == digest else { throw Failure.fixture }

        // Match MusicRefillClaim's wire format, but only for this fixed fixture.
        let auth = Data("fixture:\(password)".utf8).base64EncodedString()
        let wire = "GET /East/Track.m4a HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Basic \(auth)\r\n" +
            "Accept-Encoding: identity\r\nIf-Match: \"\(digest)\"\r\nConnection: close\r\n\r\n"
        let request = MusicWiFiRequest(host: "127.0.0.1", port: port, request: Data(wire.utf8))
        guard request.requiredInterface(loopbackTestPort: port) == .loopback else { throw Failure.route }
        let head = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: \(size)\r\nETag: \"\(digest)\"\r\n" +
            "Content-Type: audio/mp4\r\nAccept-Ranges: bytes\r\n\r\n"
        let evidence = OSAllocatedUnfairLock(initialState: Evidence())
        let deadline = ContinuousClock.now + .seconds(30)
        let stage = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fd = Darwin.open(stage.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.stage }
        var removed = false
        defer { if !removed { try? FileManager.default.removeItem(at: stage) } }
        var initial = stat()
        guard fchmod(fd, 0o600) == 0, ftruncate(fd, 0) == 0, fstat(fd, &initial) == 0,
              initial.st_size == 0, initial.st_mode & 0o7777 == 0o600 else {
            Darwin.close(fd)
            throw Failure.stage
        }

        // receive takes ownership even on denial. A chunk must be checked before
        // its write is reported and before the next chunk can be accepted.
        let result = await MusicWiFiTransfer.receive(request, expected: size, descriptor: fd, loopbackTestPort: port,
            allowed: { ContinuousClock.now < deadline && evidence.withLock { $0.valid } },
            validateHeaders: { bytes in
                evidence.withLock { state in
                    state.headers += 1
                    state.valid = state.valid && state.headers == 1 && bytes.elementsEqual(head.utf8)
                    return state.valid
                }
            }, validateChunk: { bytes in
                evidence.withLock { state in
                    let start = state.validated
                    guard state.valid, state.headers == 1, state.reported == Int64(start),
                          (1...65536).contains(bytes.count), bytes.count <= original.count - start,
                          bytes == original[start..<(start + bytes.count)] else { state.valid = false; return false }
                    state.validated += bytes.count
                    state.chunks += 1
                    return true
                }
            }, report: { count in
                evidence.withLock { state in
                    state.valid = state.valid && count > state.reported && count == Int64(state.validated)
                    state.reported = count
                }
            })

        // Check before opening anything else. The host may reuse the number,
        // but it must not still reference the original single-link file.
        var after = stat()
        if fstat(fd, &after) == 0 {
            guard after.st_dev != initial.st_dev || after.st_ino != initial.st_ino else { throw Failure.descriptor }
        } else if errno != EBADF { throw Failure.descriptor }
        let counts = evidence.withLock { $0 }
        guard counts.valid else { throw Failure.validation }
        guard result == digest else { throw Failure.transfer }
        guard counts.headers == 1, counts.chunks > 1, counts.validated == original.count,
              counts.reported == size else { throw Failure.validation }
        guard lstat(stage.path, &after) == 0, after.st_dev == initial.st_dev, after.st_ino == initial.st_ino,
              await MusicPayload.matches(url: stage, size: size, digest: digest),
              try Data(contentsOf: stage) == original else { throw Failure.readback }
        try FileManager.default.removeItem(at: stage)
        removed = true
        for folder in ["entries", ".staging"] {
            let directory = URL.cachesDirectory.appending(path: "Wharf/OfflinePlayback/\(folder)")
            if FileManager.default.fileExists(atPath: directory.path) {
                guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else { throw Failure.cache }
            }
        }
        let report = URL.cachesDirectory.appending(path: "Replay-\(run)-control.json")
        try JSONEncoder().encode(counts).write(to: report, options: .withoutOverwriting)
    }
}
#endif
