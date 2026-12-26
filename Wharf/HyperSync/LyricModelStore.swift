import CryptoKit
import Darwin
import Foundation

/// Share one instance between Lyrics and Settings. Only install starts a request;
/// cancel its calling task on Cancel or interruption. No background transfers.
actor LyricModelStore {
    enum Failure: Error, Equatable {
        case invalidManifest, busy, capacity, network, response, length, checksum, layout
    }

    /// The caller selects a fixed root and wire layout, never the downloaded data.
    enum Family: String, Sendable {
        case alignment = "WharfLyricModel"
        case readings = "WharfJapaneseReadings"

        fileprivate var names: [String] {
            switch self {
            case .alignment:
                ["CHANGES.txt", "LICENSE.md", "audio_config.json", "model_config.json", "tensors.bin", "tensors.idx",
                 "text_config.json", "tokenizer/merges.txt", "tokenizer/tokenizer_config.json", "tokenizer/vocab.json",
                 "vocab_map.json"]
            case .readings:
                ["CHANGES.txt", "LICENSE.md", "char_vocab.json", "encoder.raw", "kana_vocab.json", "lexicon.deflate",
                 "model_meta.json", "scorer.raw"]
            }
        }
    }

    struct File: Sendable {
        let name: String
        let bytes: Int64
        let sha256: String
    }

    /// App constants, never decoded from a server response or the installed files.
    struct Manifest: Sendable {
        let version: String
        let url: URL
        let sha256: String
        let files: [File]

        var bytes: Int64 {
            var total: Int64 = 0
            for file in files {
                let (sum, overflow) = total.addingReportingOverflow(file.bytes)
                guard !overflow else { return .max }
                total = sum
            }
            return total
        }

        /// Additional free space: one new tree (no archive or URL cache), plus
        /// headroom for block rounding and filesystem metadata. Keep the old tree.
        var requiredBytes: Int64 {
            let reserve: Int64 = 16 * 1_024 * 1_024
            return min(bytes, .max - reserve) + reserve
        }

        func validate(for family: Family) throws {
            let prefix = "https://github.com/iebb/wharf-models/releases/download/"
            let address = url.absoluteString
            let parts = address.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
            func component(_ text: String) -> Bool {
                (1...128).contains(text.utf8.count) && !text.hasPrefix(".") && text.allSatisfy {
                    $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))
                }
            }
            func digest(_ text: String) -> Bool {
                text.utf8.count == 64 && text.allSatisfy { $0.isASCII && $0.isHexDigit }
            }
            guard component(version), url.baseURL == nil, address.hasPrefix(prefix), parts.count == 2,
                  parts.allSatisfy({ component(String($0)) }), digest(sha256),
                  files.map(\.name) == family.names, bytes < 2_147_483_648,
                  files.allSatisfy({ $0.bytes > 0 && digest($0.sha256) }) else { throw Failure.invalidManifest }
        }
    }

    private let family: Family
    private let root: URL
    private var current: URL { root.appendingPathComponent("current", isDirectory: true) }
    private var pending: URL { root.appendingPathComponent("pending", isDirectory: true) }
    private var installing = false

    init(applicationSupport: URL = .applicationSupportDirectory, family: Family = .alignment) {
        self.family = family
        root = applicationSupport.appendingPathComponent(family.rawValue, isDirectory: true)
    }

    /// Advisory only; replace checks again on the actual volume before any request.
    func installationShortfall(for manifest: Manifest) -> Int64? {
        let support = root.deletingLastPathComponent()
        guard let free = try? support.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              free >= 0, Int64(free) < manifest.requiredBytes else { return nil }
        return manifest.requiredBytes - Int64(free)
    }

    func install(_ manifest: Manifest, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        try await replace(manifest) { folder in
            try await Transfer(manifest, folder: folder, progress: progress).run()
        }
    }

    /// A missing or different version isn't installed. Never hand off a directory
    /// on the strength of a marker or a previous successful download alone.
    func installed(_ manifest: Manifest) throws -> URL? {
        try Task.checkCancellation()
        try manifest.validate(for: family)
        guard try hasRoot() else { return nil }
        if !installing { try discardPending() }
        guard try directoryExists(current) else { return nil }
        let folder = current.appendingPathComponent(manifest.version, isDirectory: true)
        guard try directoryExists(folder) else { return nil }
        try verify(manifest, in: folder)
        return folder
    }

    enum LocalModel: Equatable, Sendable {
        case missing, otherVersion, corrupt, verified(URL)

        var verifiedFolder: URL? {
            guard case .verified(let folder) = self else { return nil }
            return folder
        }
    }

    /// Only `installed` can authorize use. A different version is evidence of
    /// stored data, not a fallback model. Never open its files or return its URL.
    func localModel(_ manifest: Manifest) throws -> LocalModel {
        do {
            if let folder = try installed(manifest) { return .verified(folder) }
            guard try hasRoot(), try directoryExists(current) else { return .missing }
            let entries = try FileManager.default.contentsOfDirectory(atPath: current.path)
            guard !entries.isEmpty else { return .missing }
            guard entries.count == 1, let name = entries.first, name != manifest.version,
                  try directoryExists(current.appendingPathComponent(name, isDirectory: true)) else { return .corrupt }
            return .otherVersion
        } catch Failure.checksum, Failure.length, Failure.layout {
            return try removableRootExists() ? .corrupt : .missing
        }
    }

    // A malformed entry at the model root can block installation too. Unlike
    // hasRoot(), this only checks for an entry to unlink, never to traverse.
    private func removableRootExists() throws -> Bool {
        guard root.isFileURL, (root.host ?? "").isEmpty else { throw Failure.layout }
        var info = stat()
        if lstat(root.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    func remove() throws {
        guard !installing else { throw Failure.busy }
        try Task.checkCancellation()
        if try removableRootExists() {
            // removeItem(atPath:) unlinks symbolic links, not their destinations.
            try FileManager.default.removeItem(atPath: root.path)
        }
    }

    private func replace(_ manifest: Manifest, receive: @Sendable (URL) async throws -> Void) async throws -> URL {
        try Task.checkCancellation()
        try manifest.validate(for: family)
        guard !installing else { throw Failure.busy }
        installing = true
        defer { installing = false }
        let manager = FileManager.default
        if try !hasRoot() {
            try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var privacy = URLResourceValues()
        privacy.isExcludedFromBackup = true
        var directory = root
        try directory.setResourceValues(privacy)
        try discardPending() // Also handles a process exit before or after the swap.
        guard let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              Int64(free) >= manifest.requiredBytes else { throw Failure.capacity }
        let folder = pending.appendingPathComponent(manifest.version, isDirectory: true)
        defer { try? discardPending() }
        let target = family == .alignment ? folder.appendingPathComponent("tokenizer", isDirectory: true) : folder
        try manager.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try Task.checkCancellation()
            try await receive(folder)
            try Task.checkCancellation()
            try verify(manifest, in: folder)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        let replacing = try directoryExists(current)
        try Task.checkCancellation()
        // Same-volume atomic publication. Never remove a working model first.
        // After a successful swap, pending is the old tree; cleanup can be retried.
        let flags = replacing ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        guard renamex_np(pending.path, current.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return current.appendingPathComponent(manifest.version, isDirectory: true)
    }

    private func hasRoot() throws -> Bool {
        guard root.isFileURL, (root.host ?? "").isEmpty else { throw Failure.layout }
        return try directoryExists(root)
    }

    private func directoryExists(_ url: URL) throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Failure.layout }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func discardPending() throws {
        if try directoryExists(pending) { try FileManager.default.removeItem(at: pending) }
    }

    private func verify(_ manifest: Manifest, in folder: URL) throws {
        let manager = FileManager.default
        guard try directoryExists(folder) else { throw Failure.layout }
        var entries = family.names
        if family == .alignment {
            let tokenizer = folder.appendingPathComponent("tokenizer", isDirectory: true)
            let tokens = entries.filter { $0.hasPrefix("tokenizer/") }.map { String($0.dropFirst("tokenizer/".count)) }
            guard try directoryExists(tokenizer),
                  Set(try manager.contentsOfDirectory(atPath: tokenizer.path)) == Set(tokens) else { throw Failure.layout }
            entries = entries.filter { !$0.contains("/") } + ["tokenizer"]
        }
        guard Set(try manager.contentsOfDirectory(atPath: folder.path)) == Set(entries) else { throw Failure.layout }

        // Read back the actual staged files in wire order, never mapping the
        // weight bank or interpreting its contents before both checks pass.
        var package = SHA256()
        for file in manifest.files {
            let url = folder.appendingPathComponent(file.name, isDirectory: false)
            let attributes = try manager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else { throw Failure.layout }
            guard (attributes[.size] as? NSNumber)?.int64Value == file.bytes else { throw Failure.length }
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? input.close() }
            var remaining = file.bytes
            var hash = SHA256()
            while remaining > 0 {
                try Task.checkCancellation()
                let size = Int(min(remaining, 512 * 1_024))
                try autoreleasepool {
                    guard let data = try input.read(upToCount: size), !data.isEmpty else { throw Failure.length }
                    hash.update(data: data)
                    package.update(data: data)
                    remaining -= Int64(data.count)
                }
            }
            guard try input.read(upToCount: 1)?.isEmpty != false else { throw Failure.length }
            guard Self.hex(hash.finalize()) == file.sha256.lowercased() else { throw Failure.checksum }
        }
        guard Self.hex(package.finalize()) == manifest.sha256.lowercased() else { throw Failure.checksum }
        try Task.checkCancellation()
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// One serial producer. Split the concatenation directly into private staged
    /// files. No response-supplied filename, offset or size determines a write.
    private final class Writer {
        let manifest: Manifest
        let folder: URL
        let progress: @Sendable (Int64) -> Void
        private var index = 0
        private var output: FileHandle?
        private var remaining: Int64 = 0
        private var total: Int64 = 0
        private var reported: Int64 = 0

        init(_ manifest: Manifest, folder: URL, progress: @escaping @Sendable (Int64) -> Void) {
            self.manifest = manifest
            self.folder = folder
            self.progress = progress
        }

        func append(_ data: Data) throws {
            guard Int64(data.count) <= manifest.bytes - total else { throw Failure.length }
            var start = data.startIndex
            while start < data.endIndex {
                if output == nil {
                    let file = manifest.files[index]
                    let url = folder.appendingPathComponent(file.name, isDirectory: false)
                    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                    remaining = file.bytes
                }
                guard let output else { throw Failure.layout }
                let count = min(Int(remaining), data.endIndex - start)
                try output.write(contentsOf: data[start..<(start + count)])
                start += count
                total += Int64(count)
                remaining -= Int64(count)
                if remaining == 0 {
                    try output.synchronize()
                    try output.close()
                    self.output = nil
                    index += 1
                }
            }
            if total > reported && (reported == 0 || total - reported >= 512 * 1_024 || total == manifest.bytes) {
                reported = total
                progress(total)
            }
        }

        func finish() throws {
            guard total == manifest.bytes, index == manifest.files.count else { throw Failure.length }
        }

        func close() { try? output?.close(); output = nil }
    }

    // GitHub's single signed redirect is used in memory, never cached or logged.
    // Do not accept arbitrary githubusercontent.com subdomains or paths.
    static func isReleaseAsset(_ url: URL) -> Bool {
        guard url.baseURL == nil, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "release-assets.githubusercontent.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              url.absoluteString.hasPrefix("https://release-assets.githubusercontent.com/") else { return false }
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        return path.count == 4 && path[0].isEmpty && path[1] == "github-production-release-asset"
            && !path[2].isEmpty && path[2].allSatisfy { $0.isASCII && $0.isNumber }
            && UUID(uuidString: String(path[3])) != nil
    }

    private static func checkResponse(_ response: URLResponse, url: URL, bytes: Int64) throws {
        guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Range") == nil,
              (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
        else { throw Failure.response }
        guard http.expectedContentLength == bytes else { throw Failure.length }
    }

    /// URLSession's private serial delegate queue exclusively owns the writer,
    /// response and failure. The launch lock fences resume against task cancellation.
    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let writer: Writer
        private var expectedURL: URL
        private var accepted = false
        private var failure: (any Error)?
        private let launch = NSLock()
        private var active: URLSessionDataTask?
        private var completion: CheckedContinuation<Void, any Error>?

        init(_ manifest: Manifest, folder: URL, progress: @escaping @Sendable (Int64) -> Void) {
            writer = Writer(manifest, folder: folder, progress: progress)
            expectedURL = manifest.url
        }

        private func request(_ url: URL) -> URLRequest {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("*", forHTTPHeaderField: "Accept-Language")
            request.setValue("Wharf", forHTTPHeaderField: "User-Agent")
            return request
        }

        func run() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.urlCredentialStorage = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.waitsForConnectivity = false
            config.timeoutIntervalForResource = 3_600
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    launch.withLock {
                        guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                        completion = continuation
                        let task = session.dataTask(with: request(expectedURL))
                        active = task
                        task.resume()
                    }
                }
            } onCancel: {
                self.launch.withLock { self.active }?.cancel()
            }
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest proposed: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard failure == nil, !accepted, expectedURL == writer.manifest.url, response.url == expectedURL,
                  let url = proposed.url, LyricModelStore.isReleaseAsset(url) else {
                failure = Failure.response
                completionHandler(nil)
                return
            }
            expectedURL = url
            completionHandler(request(url)) // Do not forward headers, a body or credentials.
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            do {
                guard failure == nil, !accepted else { throw Failure.response }
                try LyricModelStore.checkResponse(response, url: expectedURL, bytes: writer.manifest.bytes)
                accepted = true
                completionHandler(.allow)
            } catch {
                failure = error
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard accepted, failure == nil, dataTask.state != .canceling else { return }
            do { try writer.append(data) }
            catch { failure = error; dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            writer.close()
            let continuation = launch.withLock {
                defer { active = nil; completion = nil }
                return completion
            }
            do {
                if let failure { throw failure }
                guard error == nil, accepted else { throw Failure.network }
                try writer.finish()
                continuation?.resume()
            } catch { continuation?.resume(throwing: error) }
        }
    }
}
