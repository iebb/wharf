import Foundation

/// App-only bridge for copying a single read-only email attachment to a storage
/// folder. A start request uses `src.kind == "email"`, `src.user` = connection UUID,
/// `srcPath` = the unmodified opaque attachment handle, `path` = its original
/// display name, and `dstPath` = the chosen destination leaf (Keep Both may differ).
/// `src.root` is not a route. Only Copy to a writable Go storage kind is supported;
/// Telegram sends, moves, and writes to Email are intentionally out of scope.
actor EmailCopyAdapter {
    static let shared = EmailCopyAdapter()
    private static let prefix = "email-copy-"
    private static let destinations: Set<String> = ["local", "smb", "sftp", "webdav", "s3", "ftp"]

    private struct Job {
        let connectionID: UUID
        let epoch: UUID
        var data: EngineData
        var task: Task<Void, Never>?
        var cancelRequested = false
        var dispatched = false
    }
    private var jobs: [String: Job] = [:]

    func revoke(_ connectionID: UUID, epoch: UUID) {
        for id in Array(jobs.keys) {
            guard let job = jobs[id], job.connectionID == connectionID, job.epoch == epoch,
                  job.task != nil, !Self.isTerminal(job.data.state) else { continue }
            jobs[id]?.cancelRequested = true
            if !job.dispatched { job.task?.cancel() }
        }
    }

    /// Intercept before Telegram. IDs are owned only when the entire ID matches
    /// our namespace and UUID format, not merely because a substring matches.
    nonisolated static func handles(_ request: EngineRequest) -> Bool {
        switch request.op {
        case "transferStart": request.src?.kind == "email" || request.dst?.kind == "email"
        case "transferStatus", "transferCancel": request.id.map(owns) == true
        default: false
        }
    }

    nonisolated static func owns(_ id: String) -> Bool {
        guard id.hasPrefix(prefix), let uuid = UUID(uuidString: String(id.dropFirst(prefix.count))) else { return false }
        return id == prefix + uuid.uuidString
    }

    /// Literal single component, never a path. Reject unsafe names instead of
    /// trimming or rewriting the user's original or chosen destination name.
    nonisolated static func isSafeLeaf(_ name: String) -> Bool {
        NameRules.problem(for: name) == nil && name.utf8.count <= 240
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// The engine uses a single revisionUUID.base64url route encoding; never pass it through
    /// NSString/URL path decomposition, normalization, or name-based lookup.
    nonisolated static func isExactHandle(_ route: String) -> Bool {
        guard route.utf8.count <= 16_421 else { return false }
        let parts = route.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil, !parts[1].isEmpty else { return false }
        return parts[1].utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func call(_ request: EngineRequest) throws -> EngineResponse {
        switch request.op {
        case "transferStart": return try start(request)
        case "transferStatus", "transferCancel":
            guard let id = request.id, Self.owns(id) else { throw failure("notfound") }
            if request.op == "transferStatus" {
                // IDs stored in transfer history don't survive a process restart.
                return response(jobs[id]?.data ?? EngineData(id: id, state: "failed", code: "interrupted"))
            }
            if let job = jobs[id], job.task != nil, !Self.isTerminal(job.data.state) {
                jobs[id]?.cancelRequested = true
                if !job.dispatched { job.task?.cancel() }
            }
            return response(EngineData(id: id))
        default: throw failure("unsupported")
        }
    }

    private func start(_ request: EngineRequest) throws -> EngineResponse {
        try Task.checkCancellation()
        guard EmailEngine.enabled, request.action == "copy", request.src?.kind == "email",
              let user = request.src?.user, let connectionID = UUID(uuidString: user),
              let dst = request.dst, Self.destinations.contains(dst.kind) else { throw failure("unsupported") }
        guard let route = request.srcPath, Self.isExactHandle(route),
              let epoch = UUID(uuidString: String(route.prefix(36))),
              let name = request.path, Self.isSafeLeaf(name),
              let destinationName = request.dstPath, Self.isSafeLeaf(destinationName) else { throw failure("invalid-name") }
        let id = Self.prefix + UUID().uuidString
        jobs[id] = Job(connectionID: connectionID, epoch: epoch,
                       data: EngineData(id: id, state: "waiting", bytes: 0, resumes: false, backgroundCompletion: false))
        jobs[id]?.task = Task {
            await run(id: id, connectionID: connectionID, route: route, name: name,
                      dst: dst, destinationName: destinationName, replace: request.replace == true)
        }
        return response(EngineData(id: id, resumes: false, backgroundCompletion: false))
    }

    private func run(id: String, connectionID: UUID, route: String, name: String,
                     dst: EngineSpec, destinationName: String, replace: Bool) async {
        var staged: EmailStagedFile?
        var retainStaging = false
        defer {
            if !retainStaging { staged?.remove() }
            jobs[id]?.task = nil
        }
        do {
            try Task.checkCancellation()
            jobs[id]?.data.state = "copying"
            let local = try await EmailEngine.materialize(connectionID: connectionID, route: route, displayName: name)
            staged = local
            guard await EmailEngine.isCurrentRoute(route, connectionID: connectionID) else { throw failure("email_gone") }
            try Task.checkCancellation()
            guard jobs[id]?.cancelRequested == false else { throw CancellationError() }
            let leaf = local.url.lastPathComponent
            guard local.url.isFileURL, Self.isSafeLeaf(leaf) else { throw failure("invalid-name") }
            jobs[id]?.data.total = local.size
            jobs[id]?.data.hasTotal = true
            // Once dispatched, the Go job owns the result. Keep the staged
            // source alive until Go confirms its terminal state, even on Cancel.
            jobs[id]?.dispatched = true
            let started: EngineResponse
            do {
                started = try await EngineClient.callGo(EngineRequest(
                    op: "transferStart", action: "copy",
                    src: EngineSpec(kind: "local", root: local.url.deletingLastPathComponent().path), dst: dst,
                    srcPath: leaf, dstPath: destinationName, replace: replace
                ))
            } catch let error as EngineFailure {
                throw error // Go refused the start before creating a job.
            } catch {
                retainStaging = true // A malformed transport reply could follow an accepted start.
                throw failure("interrupted")
            }
            guard let goID = started.data?.id else {
                retainStaging = true
                throw failure("interrupted")
            }
            var cancelSent = false
            while true {
                if jobs[id]?.cancelRequested == true && !cancelSent {
                    do {
                        _ = try await EngineClient.callGo(EngineRequest(op: "transferCancel", id: goID))
                        cancelSent = true
                    } catch {
                        // Status is authoritative, including completion racing Cancel.
                    }
                }
                var status: EngineData
                do {
                    guard let result = try await EngineClient.callGo(EngineRequest(op: "transferStatus", id: goID)).data,
                          Self.isTerminal(result.state) || result.state == "waiting" || result.state == "copying"
                    else { throw failure("interrupted") }
                    status = result
                } catch {
                    _ = try? await EngineClient.callGo(EngineRequest(op: "transferCancel", id: goID))
                    // Do not remove the source of a Go copy we cannot inspect.
                    // EmailEngine cleans stale staging on next process use.
                    retainStaging = true
                    throw failure("interrupted")
                }
                status.id = id
                status.sourcePresent = nil // Go is reporting the temporary file, not the email.
                if status.state == "waiting" { status.state = "copying" }
                if status.hasTotal != true { status.hasTotal = true; status.total = local.size }
                jobs[id]?.data = status
                if Self.isTerminal(status.state) { return }
                try await Task.sleep(for: .milliseconds(150)) // the task itself is not canceled after dispatch
            }
        } catch {
            let job = jobs[id]
            let canceledBeforeDispatch = job?.dispatched == false && (Task.isCancelled || job?.cancelRequested == true)
            let code = (error as? EngineFailure)?.code ?? "other"
            jobs[id]?.data.state = canceledBeforeDispatch ? "canceled" : "failed"
            jobs[id]?.data.code = canceledBeforeDispatch ? nil : (code == "denied" && job?.dispatched == false ? "access-denied" : code)
            // Never surface mail/server details or temporary paths.
            if !canceledBeforeDispatch {
                jobs[id]?.data.error = switch code {
                case "interrupted": String(localized: "Couldn't confirm the copy. Check the destination before retrying.")
                case "email_gone": String(localized: "Open the attachment again before copying it.")
                case "email_auth": String(localized: "Check the sign-in details for this connection.")
                case "email_offline": String(localized: "Connect to a network, then try again.")
                default: String(localized: "Couldn't copy this attachment.")
                }
            }
            if retainStaging { jobs[id]?.data.retained = true }
        }
    }

    private static func isTerminal(_ state: String?) -> Bool {
        state == "completed" || state == "failed" || state == "canceled"
    }

    private func response(_ data: EngineData) -> EngineResponse { EngineResponse(ok: true, data: data) }
    private func failure(_ code: String) -> EngineFailure { EngineFailure(code: code, message: "", data: nil) }
}
