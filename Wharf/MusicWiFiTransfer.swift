import CryptoKit
import Darwin
import Foundation
import Network
import Security
import Synchronization

struct MusicWiFiRequest: Decodable, Sendable {
    let host: String
    let port: UInt16
    let request: Data

    func requiredInterface(loopbackTestPort: UInt16?) -> NWInterface.InterfaceType? {
        guard port != 0, (1...255).contains(host.utf8.count), host.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        #if DEBUG && targetEnvironment(simulator)
        if let loopbackTestPort, host == "127.0.0.1", port == loopbackTestPort { return .loopback }
        #endif
        guard loopbackTestPort == nil, IPv4Address(host)?.isLoopback != true, IPv6Address(host)?.isLoopback != true,
              host.lowercased() != "localhost", host.lowercased() != "localhost." else { return nil }
        return .wifi
    }

    // Go owns request construction, including the URL, credentials and strong validator.
    // Send its bytes unchanged, never a body, pipelined request or keep-alive request.
    var isSingleGET: Bool {
        request.count <= 32 * 1024 && request.starts(with: "GET ".utf8) &&
        request.range(of: Data(" HTTP/1.1\r\n".utf8)) != nil &&
        request.range(of: Data("\r\nIf-Match: ".utf8)) != nil &&
        request.range(of: Data("\r\nConnection: close\r\n".utf8)) != nil &&
        request.range(of: Data("\r\n\r\n".utf8))?.upperBound == request.endIndex
    }
}

enum MusicWiFiTransfer {
    /// Consumes the stage even if admission fails or cancellation precedes startup.
    @concurrent static func receive(
        _ request: MusicWiFiRequest, expected: Int64, descriptor: Int32, loopbackTestPort: UInt16? = nil,
        allowed: @escaping @Sendable () -> Bool,
        validateHeaders: @escaping @Sendable (Data) -> Bool,
        validateChunk: @escaping @Sendable (Data) -> Bool,
        report: @escaping @Sendable (Int64) -> Void
    ) async -> String? {
        guard descriptor >= 0 else { return nil }
        // Keep the normal admission order, including short circuiting. Only
        // the injected simulator fixture gets fixed, non-sensitive markers.
        func observed(_ pass: Bool, _ failure: StaticString) -> Bool {
            if !pass, loopbackTestPort != nil { trace(failure, .loopback) }
            return pass
        }
        if loopbackTestPort != nil { trace("preflight", .loopback) }
        let digest: String?
        if observed(!Task.isCancelled, "cancel"), observed(allowed(), "stale"),
           observed((1...8_000_000_000).contains(expected) && stage(descriptor, size: 0), "invalidStage"),
           observed(request.isSingleGET, "invalidGET"),
           let required = request.requiredInterface(loopbackTestPort: loopbackTestPort),
           let port = NWEndpoint.Port(rawValue: request.port) {
            // Arm cancellation before even creating a TLS connection. Socket
            // setup and final privacy cleanup are not part of the file lease.
            let attempt = Attempt()
            let queue = DispatchQueue(label: "ad.neko.wharf.music.wifi", qos: .utility)
            let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            watchdog.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            watchdog.setEventHandler {
                if !attempt.live {
                    trace("deactivated", required)
                    attempt.finish(nil)
                } else if !allowed() {
                    trace("stale", required)
                    attempt.finish(nil)
                }
            }
            watchdog.activate()
            defer { watchdog.cancel() }
            trace("enter", required)
            digest = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard attempt.install(continuation) else { return }
                    queue.async {
                        guard attempt.live, allowed() else { return attempt.finish(nil) }
                        trace("setup", required)
                        let transfer = Transfer(host: request.host, port: port, required: required, expected: expected,
                                                descriptor: descriptor, allowed: allowed, validateHeaders: validateHeaders,
                                                validateChunk: validateChunk, report: report, attempt: attempt)
                        trace("built", required)
                        transfer.start(request.request, queue: queue)
                    }
                }
            } onCancel: {
                attempt.finish(nil)
                trace("cancel", required)
            }
            trace("returned", required)
        } else {
            if loopbackTestPort != nil { trace("denied", .loopback) }
            digest = nil
        }
        // No file operation is running or can start after the continuation resumes.
        guard Darwin.close(descriptor) == 0, let digest, !Task.isCancelled, allowed() else { return nil }
        return digest
    }

    private static func trace(_ event: StaticString, _ required: NWInterface.InterfaceType) {
        #if DEBUG && targetEnvironment(simulator)
        if required == .loopback {
            print("WHARF_WIFI_WIRE \(event) \(Int64(Date().timeIntervalSince1970 * 1000))")
        }
        #endif
    }

    // No descriptions, addresses, credentials, validators or server output.
    private static func traceFailure(_ error: NWError, _ required: NWInterface.InterfaceType) {
        #if DEBUG && targetEnvironment(simulator)
        switch error {
        case .dns: trace("dnsFailure", required)
        case .posix: trace("posixFailure", required)
        case .tls: trace("tlsFailure", required)
        default: trace("unknownFailure", required)
        }
        #endif
    }

    /// The only shared state. Never hold the lock across a system call,
    /// continuation resume, or callback. Cancellation can therefore retire a
    /// ticket even while Network is still setting up or tearing down TLS.
    final class Attempt: Sendable {
        typealias Completion = CheckedContinuation<String?, Never>
        typealias Cleanup = @Sendable (Bool) -> Void
        private struct State: Sendable {
            var pending: Completion?
            var cleanup: Cleanup?
            var open = true
            var inUse = false
            var idle = ContinuousClock.now + .seconds(20)
        }
        private let state = Mutex(State())
        private let deadline = ContinuousClock.now + .seconds(300)

        var live: Bool {
            state.withLock { $0.open && ContinuousClock.now < min(deadline, $0.idle) }
        }

        func extend(seconds: Int) {
            state.withLock { $0.idle = ContinuousClock.now + .seconds(seconds) }
        }

        func install(_ continuation: Completion) -> Bool {
            let admitted = state.withLock { value in
                guard value.open, value.pending == nil else { return false }
                value.pending = continuation
                return true
            }
            if !admitted { continuation.resume(returning: nil) }
            return admitted
        }

        func retainDriver(untilDone cleanup: @escaping Cleanup) -> Bool {
            state.withLock { value in
                guard value.open, value.cleanup == nil else { return false }
                value.cleanup = cleanup
                return true
            }
        }

        // Lease just a single synchronous operation. Never wait for a network
        // event, response or cancellation callback. A late callback cannot use
        // a recycled descriptor or submit a request after the owner returns.
        func perform(_ operation: () -> Bool) -> Bool {
            let admitted = state.withLock { value in
                guard value.open, !value.inUse, value.pending != nil,
                      ContinuousClock.now < min(deadline, value.idle) else { return false }
                value.inUse = true
                return true
            }
            guard admitted else { return false }
            let result = operation()
            let cancelled = state.withLock { value in
                value.inUse = false
                return !value.open
            }
            if cancelled { drain(nil) }
            return !cancelled && result
        }

        func finish(_ digest: String?) {
            let unoccupied = state.withLock { value in
                guard value.open else { return false }
                value.open = false
                return !value.inUse
            }
            // Exactly one owner drains: either this terminal event, or the
            // returning operation if cancellation won while it held the lease.
            if unoccupied { drain(digest) }
        }

        private func drain(_ digest: String?) {
            let (pending, cleanup) = state.withLock { value -> (Completion?, Cleanup?) in
                defer { value.pending = nil; value.cleanup = nil }
                return (value.pending, value.cleanup)
            }
            if let cleanup {
                DispatchQueue.global(qos: .utility).async { cleanup(digest != nil) }
            }
            pending?.resume(returning: digest)
        }
    }

    private static func stage(_ fd: Int32, size: Int64) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) &&
            info.st_mode & 0o7777 == 0o600 && info.st_nlink == 1 && info.st_uid == geteuid() && info.st_size == size
    }

    /// A denied path is terminal. Even a new, eligible path cannot revive this GET.
    struct PathGate {
        private var lost = false

        mutating func allows(_ path: NWPath?, required: NWInterface.InterfaceType) -> Bool {
            allows(status: path?.status, usesRequired: path?.usesInterfaceType(required) == true,
                   cellular: path?.usesInterfaceType(.cellular) != false, expensive: path?.isExpensive != false,
                   constrained: path?.isConstrained != false || path?.isUltraConstrained != false)
        }

        mutating func allows(status: NWPath.Status?, usesRequired: Bool, cellular: Bool, expensive: Bool, constrained: Bool) -> Bool {
            if status != .satisfied || !usesRequired || cellular || expensive || constrained { lost = true }
            return !lost
        }
    }

    /// One bounded receive at a time. After the payload we request just a single
    /// byte: any content instead of a clean read-close invalidates the stage.
    struct Response {
        private static let headerLimit = 32 * 1024
        private var suffix: UInt32 = 0
        private var headers = Data()
        private var validated = false
        private let expected: Int64
        private(set) var received: Int64 = 0

        init(expected: Int64) { self.expected = expected }

        var maximumLength: Int {
            if !validated { return min(Self.headerLimit - headers.count, Int(expected)) }
            return min(64 * 1024, max(1, Int(expected - received)))
        }

        var exact: Bool { validated && received == expected }

        mutating func payload(_ data: Data, validateHeaders: (Data) -> Bool, validateChunk: (Data) -> Bool) -> Data? {
            guard data.count <= maximumLength else { return nil }
            var body = data
            if !validated {
                // Match CRLF CRLF across receives. Copy only header bytes; keep even
                // the first payload as a slice of the original network buffer.
                for index in data.indices {
                    suffix = (suffix << 8) | UInt32(data[index])
                    guard suffix == 0x0D0A0D0A else { continue }
                    headers.append(data[...index])
                    guard validateHeaders(headers) else { return nil }
                    validated = true
                    headers = Data()
                    body = data[(index + 1)...]
                    break
                }
                if !validated {
                    headers.append(data)
                    return headers.count < Self.headerLimit ? Data() : nil
                }
            }
            guard Int64(body.count) <= expected - received, body.isEmpty || validateChunk(body) else { return nil }
            received += Int64(body.count)
            return body
        }
    }

    /// Mutable response state is confined to the connection's serial queue.
    /// The separate teardown touches only immutable Network handles.
    private final class Transfer: @unchecked Sendable {
        private let attempt: Attempt
        private let connection: NWConnection
        private let privacy: NWParameters.PrivacyContext
        private let required: NWInterface.InterfaceType
        private let descriptor: Int32
        private let allowed: @Sendable () -> Bool
        private let validateHeaders: @Sendable (Data) -> Bool
        private let validateChunk: @Sendable (Data) -> Bool
        private let report: @Sendable (Int64) -> Void
        private var pathTimer: (any DispatchSourceTimer)?
        private var pathGate = PathGate()
        private var sent = false
        private var response: Response
        private var hash = SHA256()

        init(host: String, port: NWEndpoint.Port, required: NWInterface.InterfaceType, expected: Int64,
             descriptor: Int32, allowed: @escaping @Sendable () -> Bool,
             validateHeaders: @escaping @Sendable (Data) -> Bool, validateChunk: @escaping @Sendable (Data) -> Bool,
             report: @escaping @Sendable (Int64) -> Void, attempt: Attempt) {
            self.attempt = attempt
            MusicWiFiTransfer.trace("tls", required)
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
            sec_protocol_options_set_tls_server_name(options, host)
            sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
            // Keep Network's native chain and name verification. No shared session or logs.
            MusicWiFiTransfer.trace("privacy", required)
            let privacy = NWParameters.PrivacyContext(description: "Music transfer")
            privacy.disableLogging()
            MusicWiFiTransfer.trace("options", required)
            let parameters = NWParameters(tls: tls)
            parameters.setPrivacyContext(privacy)
            parameters.requiredInterfaceType = required
            parameters.prohibitedInterfaceTypes = required == .wifi ? [.cellular, .loopback] : [.cellular]
            parameters.prohibitExpensivePaths = true
            parameters.prohibitConstrainedPaths = true
            parameters.allowUltraConstrainedPaths = false
            parameters.multipathServiceType = .disabled
            parameters.serviceClass = .background
            self.privacy = privacy
            MusicWiFiTransfer.trace("creating", required)
            self.connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
            MusicWiFiTransfer.trace("created", required)
            self.required = required
            self.descriptor = descriptor
            self.allowed = allowed
            #if DEBUG && targetEnvironment(simulator)
            self.validateHeaders = { bytes in
                let accepted = validateHeaders(bytes)
                if accepted { MusicWiFiTransfer.trace("headers", required) }
                return accepted
            }
            #else
            self.validateHeaders = validateHeaders
            #endif
            self.validateChunk = validateChunk
            self.report = report
            self.response = Response(expected: expected)
        }

        private var active: Bool { attempt.live && allowed() }

        private var usable: Bool {
            active && connection.state == .ready && pathGate.allows(connection.currentPath, required: required)
        }

        func start(_ bytes: Data, queue: DispatchQueue) {
            guard active else { return finish() }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if !(self.sent ? self.usable : self.active) {
                    MusicWiFiTransfer.trace("deactivated", self.required)
                    self.finish()
                }
            }
            pathTimer = timer
            timer.activate()
            connection.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                guard self.pathGate.allows(path, required: self.required), self.sent ? self.usable : self.active else {
                    MusicWiFiTransfer.trace("pathDenied", self.required)
                    return self.finish()
                }
            }
            connection.viabilityUpdateHandler = { [weak self] viable in
                if !viable, let self {
                    MusicWiFiTransfer.trace("notViable", self.required)
                    self.finish()
                }
            }
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, self.attempt.live else { return }
                switch state {
                case .setup, .preparing:
                    MusicWiFiTransfer.trace("preparing", self.required)
                    if self.sent { self.finish() }
                case .ready:
                    MusicWiFiTransfer.trace("ready", self.required)
                    self.send(bytes)
                case .waiting(let error): // Never wait for another path or restart.
                    MusicWiFiTransfer.trace("waiting", self.required)
                    MusicWiFiTransfer.traceFailure(error, self.required)
                    self.finish()
                case .failed(let error):
                    MusicWiFiTransfer.trace("failed", self.required)
                    MusicWiFiTransfer.traceFailure(error, self.required)
                    self.finish()
                default:
                    MusicWiFiTransfer.trace("unavailable", self.required)
                    self.finish()
                }
            }
            guard active, attempt.retainDriver(untilDone: { [self] success in
                // A revoked receiver cannot send, write or publish. Releasing
                // the writer doesn't depend on this framework cleanup returning.
                pathTimer?.cancel()
                if success { connection.cancel() } else { connection.forceCancel() }
                privacy.flushCache()
                MusicWiFiTransfer.trace("flushed", required)
            }) else { return finish() }
            guard active, attempt.perform({
                guard self.active else { return false }
                MusicWiFiTransfer.trace("starting", required)
                connection.start(queue: queue)
                MusicWiFiTransfer.trace("startReturned", required)
                return true
            }) else { return finish() }
        }

        private func send(_ bytes: Data) {
            guard !sent, let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
                MusicWiFiTransfer.trace("noMetadata", required)
                return finish()
            }
            if let alpn = sec_protocol_metadata_get_negotiated_protocol(tls.securityProtocolMetadata),
               String(cString: alpn) != "http/1.1" {
                MusicWiFiTransfer.trace("protocolDenied", required)
                return finish()
            }
            guard usable, attempt.perform({
                guard self.usable else { return false }
                sent = true
                MusicWiFiTransfer.trace("submitting", required)
                connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if let error {
                        MusicWiFiTransfer.trace("sendError", self.required)
                        MusicWiFiTransfer.traceFailure(error, self.required)
                        return self.finish()
                    }
                    MusicWiFiTransfer.trace("sent", self.required)
                    self.read()
                })
                return true
            }) else {
                // Cancellation can win the lease after send was submitted.
                if sent { MusicWiFiTransfer.trace("deactivated", required) }
                else { MusicWiFiTransfer.trace("readyDenied", required) }
                return finish()
            }
        }

        private func read() {
            guard usable else {
                MusicWiFiTransfer.trace("pathLost", required)
                return finish()
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: response.maximumLength) { [weak self] data, context, complete, error in
                guard let self else { return }
                // Require Network's error-free end of the TLS stream, not just Content-Length.
                let eof = complete && context?.isFinal != false
                if let error {
                    MusicWiFiTransfer.trace("readError", self.required)
                    MusicWiFiTransfer.traceFailure(error, self.required)
                    return self.finish()
                }
                guard self.usable else {
                    MusicWiFiTransfer.trace("pathLost", self.required)
                    return self.finish()
                }
                guard eof || data?.isEmpty == false,
                      let body = self.response.payload(data ?? Data(), validateHeaders: self.validateHeaders,
                                                       validateChunk: self.validateChunk) else {
                    MusicWiFiTransfer.trace("decodeError", self.required)
                    return self.finish()
                }
                guard body.isEmpty || self.write(body) else {
                    MusicWiFiTransfer.trace("writeError", self.required)
                    return self.finish()
                }
                if !body.isEmpty && self.response.exact { MusicWiFiTransfer.trace("body", self.required) }
                if eof {
                    MusicWiFiTransfer.trace("eof", self.required)
                    guard self.response.exact, self.usable, self.attempt.perform({
                        Darwin.fsync(self.descriptor) == 0 && MusicWiFiTransfer.stage(self.descriptor, size: self.response.received)
                    }), self.usable else {
                        MusicWiFiTransfer.trace("eofError", self.required)
                        return self.finish()
                    }
                    MusicWiFiTransfer.trace("success", self.required)
                    self.finish(self.hash.finalize().map { String(format: "%02x", $0) }.joined())
                } else {
                    self.attempt.extend(seconds: self.response.exact ? 5 : 20)
                    self.read()
                }
            }
        }

        private func write(_ body: Data) -> Bool {
            let start = response.received - Int64(body.count)
            let written = body.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    guard usable else { return false }
                    guard attempt.perform({
                        let n = Darwin.pwrite(descriptor, buffer.baseAddress!.advanced(by: offset),
                                              buffer.count - offset, start + Int64(offset))
                        if n < 0, errno == EINTR { return true }
                        guard n > 0 else { return false }
                        offset += n
                        return true
                    }) else { return false }
                }
                return true
            }
            guard written else { return false }
            hash.update(data: body)
            return attempt.perform {
                guard self.active else { return false }
                report(response.received)
                return true
            }
        }

        private func finish(_ digest: String? = nil) {
            attempt.finish(digest)
        }
    }
}
