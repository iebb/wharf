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
        let digest: String?
        if !Task.isCancelled, allowed(), (1...8_000_000_000).contains(expected), stage(descriptor, size: 0),
           request.isSingleGET, let required = request.requiredInterface(loopbackTestPort: loopbackTestPort),
           let port = NWEndpoint.Port(rawValue: request.port) {
            let transfer = Transfer(host: request.host, port: port, required: required, expected: expected,
                                    descriptor: descriptor, allowed: allowed, validateHeaders: validateHeaders,
                                    validateChunk: validateChunk, report: report)
            defer { withExtendedLifetime(transfer) {} }
            digest = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    transfer.queue.async { transfer.start(request.request, continuation) }
                }
            } onCancel: {
                transfer.cancel()
            }
        } else {
            digest = nil
        }
        // The queue relinquishes the only writer before resuming the continuation.
        guard Darwin.close(descriptor) == 0, let digest, !Task.isCancelled, allowed() else { return nil }
        return digest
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

    /// All connection callbacks, the deadline source and the sole writer run on
    /// `queue`. Only the cancellation flag is shared with the awaiting task.
    private final class Transfer: @unchecked Sendable {
        let queue = DispatchQueue(label: "ad.neko.wharf.music.wifi", qos: .background)
        private let cancelled = Mutex(false)
        private let connection: NWConnection
        private let privacy: NWParameters.PrivacyContext
        private let required: NWInterface.InterfaceType
        private let descriptor: Int32
        private let allowed: @Sendable () -> Bool
        private let validateHeaders: @Sendable (Data) -> Bool
        private let validateChunk: @Sendable (Data) -> Bool
        private let report: @Sendable (Int64) -> Void
        private let deadline = ContinuousClock.now + .seconds(300)
        private var idle = ContinuousClock.now + .seconds(20)
        private var timer: (any DispatchSourceTimer)?
        private var pending: CheckedContinuation<String?, Never>?
        private var pathGate = PathGate()
        private var sent = false
        private var response: Response
        private var hash = SHA256()

        init(host: String, port: NWEndpoint.Port, required: NWInterface.InterfaceType, expected: Int64,
             descriptor: Int32, allowed: @escaping @Sendable () -> Bool,
             validateHeaders: @escaping @Sendable (Data) -> Bool, validateChunk: @escaping @Sendable (Data) -> Bool,
             report: @escaping @Sendable (Int64) -> Void) {
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
            sec_protocol_options_set_tls_server_name(options, host)
            sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
            // Keep Network's native chain and name verification. No shared session or logs.
            let privacy = NWParameters.PrivacyContext(description: "Music transfer")
            privacy.disableLogging()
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
            self.connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
            self.required = required
            self.descriptor = descriptor
            self.allowed = allowed
            #if DEBUG && targetEnvironment(simulator)
            self.validateHeaders = { bytes in
                let accepted = validateHeaders(bytes)
                if accepted && required == .loopback { print("WHARF_WIFI_WIRE headers") }
                return accepted
            }
            #else
            self.validateHeaders = validateHeaders
            #endif
            self.validateChunk = validateChunk
            self.report = report
            self.response = Response(expected: expected)
        }

        func cancel() {
            cancelled.withLock { $0 = true }
            if connection.state != .setup { connection.forceCancel() }
            queue.async { self.finish() }
        }

        private var active: Bool {
            pending != nil && !cancelled.withLock { $0 } && ContinuousClock.now < min(deadline, idle) && allowed()
        }

        private var usable: Bool {
            active && connection.state == .ready && pathGate.allows(connection.currentPath, required: required)
        }

        func start(_ bytes: Data, _ continuation: CheckedContinuation<String?, Never>) {
            pending = continuation
            guard active else { return finish() }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if !(self.sent ? self.usable : self.active) { self.finish() }
            }
            self.timer = timer
            timer.activate()
            connection.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                guard self.pathGate.allows(path, required: self.required), self.sent ? self.usable : self.active else {
                    return self.finish()
                }
            }
            connection.viabilityUpdateHandler = { [weak self] viable in
                if !viable { self?.finish() }
            }
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, self.pending != nil else { return }
                switch state {
                case .setup, .preparing:
                    if self.sent { self.finish() }
                case .ready:
                    #if DEBUG && targetEnvironment(simulator)
                    if self.required == .loopback { print("WHARF_WIFI_WIRE ready") }
                    #endif
                    self.send(bytes)
                default: // Including .waiting: never wait for another path or restart.
                    self.finish()
                }
            }
            connection.start(queue: queue)
        }

        private func send(_ bytes: Data) {
            guard !sent, let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
                return finish()
            }
            if let alpn = sec_protocol_metadata_get_negotiated_protocol(tls.securityProtocolMetadata),
               String(cString: alpn) != "http/1.1" { return finish() }
            guard usable else { return finish() }
            sent = true
            connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                guard error == nil else { return self.finish() }
                #if DEBUG && targetEnvironment(simulator)
                if self.required == .loopback { print("WHARF_WIFI_WIRE sent") }
                #endif
                self.read()
            })
        }

        private func read() {
            guard usable else { return finish() }
            connection.receive(minimumIncompleteLength: 1, maximumLength: response.maximumLength) { [weak self] data, context, complete, error in
                guard let self else { return }
                // Require Network's error-free end of the TLS stream, not just Content-Length.
                let eof = complete && context?.isFinal != false
                guard error == nil, self.usable, eof || data?.isEmpty == false,
                      let body = self.response.payload(data ?? Data(), validateHeaders: self.validateHeaders,
                                                       validateChunk: self.validateChunk),
                      body.isEmpty || self.write(body) else { return self.finish() }
                #if DEBUG && targetEnvironment(simulator)
                if self.required == .loopback {
                    if !body.isEmpty && self.response.exact { print("WHARF_WIFI_WIRE body") }
                    if eof { print("WHARF_WIFI_WIRE eof") }
                }
                #endif
                if eof {
                    guard self.response.exact, self.usable, Darwin.fsync(self.descriptor) == 0,
                          MusicWiFiTransfer.stage(self.descriptor, size: self.response.received), self.usable else { return self.finish() }
                    self.finish(self.hash.finalize().map { String(format: "%02x", $0) }.joined())
                } else {
                    self.idle = ContinuousClock.now + .seconds(self.response.exact ? 5 : 20)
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
                    let n = Darwin.pwrite(descriptor, buffer.baseAddress!.advanced(by: offset),
                                          buffer.count - offset, start + Int64(offset))
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { return false }
                    offset += n
                }
                return true
            }
            guard written else { return false }
            hash.update(data: body)
            report(response.received)
            return true
        }

        private func finish(_ digest: String? = nil) {
            guard let pending else { return }
            self.pending = nil
            timer?.cancel()
            if digest == nil { connection.forceCancel() } else { connection.cancel() }
            privacy.flushCache()
            pending.resume(returning: digest)
        }
    }
}
