import Foundation

struct EmailAttachment: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let sender: String
    let sent: Date?
    let mimeType: String
}

struct EmailStagedFile: Sendable {
    let url: URL
    let size: Int64

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

/// Email is a fixture-gated, app-only reader. The file engine receives a
/// credential only for one IMAP operation, never in a saved route or copy job.
nonisolated enum EmailEngine {
    static var enabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["WHARF_EMAIL_ATTACHMENTS_FIXTURE"] == "1"
        #else
        false
        #endif
    }

    static func permits(_ service: Service) -> Bool { service != .email || enabled }

    private struct LiveAccount {
        let connection: Connection
        let epoch: UUID
    }

    @MainActor private static var accounts: [UUID: LiveAccount] = [:]
    @MainActor private static var active: [UUID: [String: EmailWork]] = [:]
    private static let stagingRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("WharfEmailOpened", isDirectory: true)
    private static let cleanStaging: Void = { try? FileManager.default.removeItem(at: stagingRoot) }()

    @MainActor static func register(_ connection: Connection) {
        guard enabled, connection.service == .email else { return }
        guard let storedEpoch = UUID(uuidString: connection.fingerprint) else { return }
        if let previous = accounts[connection.id], previous.epoch != storedEpoch {
            cancelAccountReads(connection.id)
            cancelAccountCopies(connection.id, epoch: previous.epoch)
        }
        accounts[connection.id] = LiveAccount(connection: connection, epoch: storedEpoch)
    }

    @MainActor static func forget(_ id: UUID) {
        let epoch = accounts.removeValue(forKey: id)?.epoch
        cancelAccountReads(id)
        if let epoch { cancelAccountCopies(id, epoch: epoch) }
    }

    @MainActor private static func cancelAccountCopies(_ id: UUID, epoch: UUID) {
        Task { await EmailCopyAdapter.shared.revoke(id, epoch: epoch) }
    }

    @MainActor private static func cancelAccountReads(_ id: UUID) {
        guard let work = active.removeValue(forKey: id) else { return }
        for item in work.values { item.cancel() }
    }

    @MainActor private static func insert(_ work: EmailWork, for id: UUID, epoch: UUID) throws {
        guard isCurrent(id, epoch: epoch) else { throw failure("email_gone") }
        active[id, default: [:]][work.id] = work
    }

    @MainActor private static func remove(_ work: EmailWork, from id: UUID) {
        active[id]?.removeValue(forKey: work.id)
        if active[id]?.isEmpty == true { active.removeValue(forKey: id) }
    }

    @MainActor private static func account(_ id: UUID) throws -> (EngineSpec, UUID) {
        guard enabled, let live = accounts[id] else { throw failure("email_gone") }
        let c = live.connection
        guard c.address == "127.0.0.1" else { throw failure("email_unavailable") }
        guard let password = EmailCredentials.password(for: id), !password.isEmpty else { throw failure("email_auth") }
        return (makeSpec(host: c.address, port: c.port ?? 993, user: c.user, password: password), live.epoch)
    }

    @MainActor private static func isCurrent(_ id: UUID, epoch: UUID) -> Bool {
        accounts[id]?.epoch == epoch
    }

    static func testConnection(host: String, port: Int, user: String, password: String) async throws {
        guard enabled, host == "127.0.0.1" else { throw failure("email_unavailable") }
        _ = try await read(EngineRequest(op: "emailTest", spec: makeSpec(host: host, port: port, user: user, password: password)))
    }

    static func mailboxes(connection: Connection) async throws -> [String] {
        let (spec, epoch) = try await account(connection.id)
        let response = try await read(EngineRequest(op: "emailMailboxes", spec: spec), scope: (connection.id, epoch))
        guard await isCurrent(connection.id, epoch: epoch) else { throw failure("email_gone") }
        return response.data?.mailboxes ?? []
    }

    static func attachments(connection: Connection, mailbox: String) async throws -> [EmailAttachment] {
        let (spec, epoch) = try await account(connection.id)
        let response = try await read(EngineRequest(op: "emailAttachments", spec: spec, path: mailbox), scope: (connection.id, epoch))
        guard await isCurrent(connection.id, epoch: epoch) else { throw failure("email_gone") }
        return (response.data?.emailAttachments ?? []).map { item in
            let date = item.sent.flatMap { ISO8601DateFormatter().date(from: $0) }
            return EmailAttachment(id: epoch.uuidString + "." + item.id, name: item.name, sender: item.sender, sent: date, mimeType: item.mimeType)
        }
    }

    @MainActor static func open(attachment: EmailAttachment, from connection: Connection, using viewer: ViewerCenter) async throws {
        _ = try account(connection.id)
        guard isCurrentRoute(attachment.id, connectionID: connection.id) else { throw failure("email_gone") }
        let file = FileRef(location: .connection(connection.id), directory: "", name: attachment.name,
                           size: nil, handle: attachment.id)
        viewer.openEmail(file, mimeType: attachment.mimeType)
    }

    @MainActor static func isCurrentRoute(_ route: String, connectionID: UUID) -> Bool {
        guard let epoch = accounts[connectionID]?.epoch,
              let prefix = route.split(separator: ".", maxSplits: 1).first else { return false }
        return UUID(uuidString: String(prefix)) == epoch
    }

    static func materialize(connectionID: UUID, route: String, displayName: String) async throws -> EmailStagedFile {
        let (spec, epoch) = try await account(connectionID)
        let routeParts = route.split(separator: ".", omittingEmptySubsequences: false)
        guard routeParts.count == 2, UUID(uuidString: String(routeParts[0])) == epoch,
              !routeParts[1].isEmpty, routeParts[1].utf8.count <= 16_384,
              routeParts[1].utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw failure("email_gone")
        }
        let partID = String(routeParts[1])
        let leaf = safeLeaf(displayName)
        _ = cleanStaging
        let fm = FileManager.default
        let dir = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let raw = dir.appendingPathComponent("payload", isDirectory: false)
        let ready = dir.appendingPathComponent(leaf, isDirectory: false)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var publish = false
        defer { if !publish { try? fm.removeItem(at: dir) } }
        let response = try await read(EngineRequest(op: "emailMaterialize", spec: spec, path: partID,
                                                  dst: EngineSpec(kind: "local", root: dir.path)), scope: (connectionID, epoch))
        try Task.checkCancellation()
        guard await isCurrent(connectionID, epoch: epoch) else { throw failure("email_gone") }
        let values = try raw.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let result = response.data?.bytes, result >= 0,
              values.fileSize.map({ Int64($0) }) == result else { throw failure("email_unavailable") }
        if raw != ready { try fm.moveItem(at: raw, to: ready) }
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: ready.path)
        publish = true
        return EmailStagedFile(url: ready, size: result)
    }

    static func safeLeaf(_ display: String) -> String {
        let replaced = String(display.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || $0 == "/" || $0 == "\\" ? "_" : String($0)
        }.joined()).trimmingCharacters(in: .whitespacesAndNewlines)
        guard NameRules.problem(for: replaced) == nil, replaced.utf8.count <= 240 else { return "Attachment" }
        return replaced
    }

    static func failure(_ code: String) -> EngineFailure { EngineFailure(code: code, message: "", data: nil) }

    private static func makeSpec(host: String, port: Int, user: String, password: String) -> EngineSpec {
        EngineSpec(kind: "email", host: host, port: String(port), user: user, pass: password)
    }

    private static func read(_ operation: EngineRequest, scope: (id: UUID, epoch: UUID)? = nil) async throws -> EngineResponse {
        let work = EmailWork()
        var pending = operation
        pending.id = work.id
        let request = pending
        try Task.checkCancellation()
        if let scope { try await insert(work, for: scope.id, epoch: scope.epoch) }
        let result: Result<EngineResponse, any Error> = await withTaskCancellationHandler {
            let response: EngineResponse
            do {
                response = try await EngineClient.callEmailGo(request, shouldRun: { !work.isCancelled })
                try Task.checkCancellation()
                guard !work.isCancelled else { throw CancellationError() }
            } catch let error as EngineFailure {
                let mapped: any Error = switch error.code {
                case "auth": failure("email_auth")
                case "tls": failure("email_tls")
                case "offline": failure("email_offline")
                case "timeout": failure("email_timeout")
                case "notfound": failure("email_gone")
                case "canceled": CancellationError()
                default: failure("email_unavailable")
                }
                return .failure(mapped)
            } catch {
                return .failure(error)
            }
            return .success(response)
        } onCancel: {
            work.cancel()
        }
        if let scope { await remove(work, from: scope.id) }
        return try result.get()
    }
}

/// Checked both before the queued bridge call and when it returns. Once the
/// Go operation is registered, a separate lane closes the active session.
private final class EmailWork: @unchecked Sendable {
    let id = UUID().uuidString
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let send = lock.withLock {
            if cancelled { return false }
            cancelled = true
            return true
        }
        guard send else { return }
        Task { _ = try? await EngineClient.callEmailGo(EngineRequest(op: "emailCancel", id: id)) }
    }
}
