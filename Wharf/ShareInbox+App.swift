import Darwin
import Foundation
import WharfTelegram

/// Telegram sends Save to Wharf handed to the app. Each file starts once, as
/// an ordinary Transfers job ("From Save to Wharf"); a file is marked started
/// before its send begins, so a relaunch never posts it twice.
@MainActor
enum ShareInbox {
    typealias SessionLookup = @MainActor (AppModel, Connection) async -> Int64?
    // Serialize access to each inbox, including while checking its session.
    private static var running: Set<URL> = []
    private static var pending: [URL: @MainActor () async -> Void] = [:]

    static func process(_ model: AppModel, inbox suppliedInbox: URL? = nil,
                        signedInUserID: @escaping SessionLookup = { await $0.telegramAccount($1)?.userID }) async {
        guard !Task.isCancelled, let inbox = (suppliedInbox ?? model.shareInbox)?.standardizedFileURL else { return }
        guard running.insert(inbox).inserted else {
            // A second activation can follow a new handoff while the first
            // snapshot is suspended. One fresh pass covers all such arrivals.
            pending[inbox] = { await scan(model, inbox: inbox, signedInUserID: signedInUserID) }
            return
        }
        defer { running.remove(inbox) }
        await scan(model, inbox: inbox, signedInUserID: signedInUserID)
        while let next = pending.removeValue(forKey: inbox) {
            // Cancellation of the first activation doesn't cancel the next.
            await Task { @MainActor in await next() }.value
        }
    }

    private static func scan(_ model: AppModel, inbox: URL, signedInUserID: SessionLookup) async {
        guard (try? inbox.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return }
        for var record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            for index in record.entries.indices where !record.entries[index].started {
                guard !Task.isCancelled else { return }
                let entry = record.entries[index]
                guard entry.stopCode == nil, entry.stopCleared != true else { continue }
                // Check each entry: a previous admission may have suspended
                // across a reconnect. Cancellation during lookup isn't an attempt.
                let destination = record.destination
                let version = stagedVersion(entry, record: record, inbox: inbox, model: model)
                let matches = await accountMatches(destination, model: model, signedInUserID: signedInUserID)
                guard !Task.isCancelled else { return }
                guard isCurrent(record, in: inbox) else { break }
                record.entries[index].started = true
                // Commit both fields atomically before dispatch or publishing a
                // row. A crash in between must not turn a stop into a possible send.
                let stop: EngineFailure?
                if !matches { stop = accountNotVerified }
                else if !destination.canSendFiles { stop = denied }
                else if let version, stagedVersion(entry, record: record, inbox: inbox, model: model) == version { stop = nil }
                else { stop = preparationFailed }
                record.entries[index].stopCode = stop?.code
                guard (try? record.write(in: inbox)) != nil else { break }
                // A missing or changed owner is terminal even if the old
                // account later returns. Keep the source for manual recovery.
                if let stop {
                    model.noteShareFailure(name: entry.file, record: record, error: stop)
                    continue
                }
                do {
                    try await model.startTransfer(action: "copy", name: entry.file, source: .shareInbox,
                                                  sourceDirectory: record.id.uuidString,
                                                  destination: destination.location, destinationDirectory: destination.path,
                                                  replace: false, destinationChat: destination.chatTitle,
                                                  expectedTelegramAccountID: destination.chat?.accountID,
                                                  expectedCopySource: version)
                } catch {
                    let failure = admissionFailure(error)
                    if failure.data?.destinationExists == false, isCurrent(record, in: inbox) {
                        record.entries[index].stopCode = failure.code
                        // If this fails, settlement retries before clearing the row.
                        try? record.write(in: inbox)
                    }
                    model.noteShareFailure(name: entry.file, record: record, error: failure)
                }
            }
        }
        // Recover from a crash before saving Transfers, or Clear Finished.
        // Only an explicit stop proves non-dispatch. Never infer it from the
        // current account for a previously attempted file.
        for record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            for entry in record.entries where entry.started && entry.stopCleared != true {
                if receiptIndex(for: entry, in: record, model: model) == nil {
                    model.noteShareFailure(name: entry.file, record: record, error: recoveryFailure(entry.stopCode))
                }
            }
        }
        removeFinished(model, inbox: inbox)
    }

    fileprivate static let accountNotVerified = EngineFailure(code: "send-account-unverified",
                                                            message: TelegramProblem(kind: .accountNotVerified).message(), data: nil)

    private static let denied = EngineFailure(code: "denied", message: TelegramProblem(kind: .readOnly).message(), data: nil)
    private static let preparationFailed = EngineFailure(code: "send-preparation-failed",
                                                         message: TelegramProblem(kind: .preparationFailed).message(), data: nil)

    // Older rows carry no destination flag for these three definite stops.
    // A canceled/failed row without such proof may still represent a send.
    private static func stopCode(_ code: String, destinationExists: Bool?) -> String? {
        guard destinationExists != true, !["unconfirmed", "send-unconfirmed", "interrupted"].contains(code),
              destinationExists == false || [accountNotVerified.code, preparationFailed.code, denied.code].contains(code) else { return nil }
        return code.isEmpty ? preparationFailed.code : code
    }

    private static func admissionFailure(_ error: Error) -> EngineFailure {
        if error is CancellationError || error is TelegramUploadFailure {
            return TelegramEngineAdapter.sendFailure(error)
        }
        // A malformed admission reply isn't proof that nothing started.
        guard let failure = error as? EngineFailure else { return recoveryFailure(nil) }
        if failure.code == "send-unconfirmed" { return TelegramEngineAdapter.failure(TelegramUploadFailure.unconfirmed) }
        guard let code = stopCode(failure.code, destinationExists: failure.data?.destinationExists) else { return recoveryFailure(nil) }
        return EngineFailure(code: code, message: failure.message, data: EngineData(destinationExists: false))
    }

    private static func recoveryFailure(_ code: String?) -> EngineFailure {
        if code == accountNotVerified.code { return accountNotVerified }
        if code == denied.code { return denied }
        if code == preparationFailed.code { return preparationFailed }
        if let code, let stop = stopCode(code, destinationExists: false) {
            return EngineFailure(code: stop, message: "", data: EngineData(destinationExists: false))
        }
        return EngineFailure(code: "unconfirmed", message: TelegramProblem(kind: .unconfirmed).message(), data: nil)
    }

    private static func accountMatches(_ destination: ShareDestination, model: AppModel,
                                       signedInUserID: SessionLookup) async -> Bool {
        guard destination.kind == .telegram,
              let owner = destination.chat?.accountID, owner > 0,
              let session = model.telegramBrowseSession(destination.location), session.account == String(owner),
              let connection = model.connections.first(where: { $0.id == session.connection }) else { return false }
        // The device session may already have changed before the saved
        // connection is updated. Also reject a login change during this await.
        let active = await signedInUserID(model, connection)
        return active == owner && model.telegramBrowseSession(destination.location) == session
    }

    private static func accepts(_ destination: ShareDestination, model: AppModel) -> Bool {
        !destination.kind.isSampleFixture && !model.isSampleFixture(destination.location)
    }

    // A session check can suspend across a change of chat or a stop. Don't
    // overwrite that choice with the snapshot from before the lookup.
    private static func isCurrent(_ record: ShareHandoff, in inbox: URL) -> Bool {
        let url = record.recordURL(in: inbox)
        guard DownloadDestination.hasExactRegularFile(named: url.lastPathComponent, in: inbox),
              let data = try? Data(contentsOf: url),
              let current = try? JSONDecoder().decode(ShareHandoff.self, from: data) else { return false }
        return current == record && current.destination.path.utf8.elementsEqual(record.destination.path.utf8)
    }

    private static func stagedVersion(_ entry: ShareHandoff.Entry, record: ShareHandoff, inbox: URL,
                                      model: AppModel) -> LocalTransferVersion? {
        // startTransfer resolves .shareInbox from the model, not a caller-supplied root.
        guard model.shareInbox?.standardizedFileURL == inbox,
              let folder = DownloadDestination.directoryURL(root: inbox, path: record.id.uuidString) else { return nil }
        return DownloadDestination.replacementFile(named: entry.file, in: folder)
    }

    /// Both recovery and cleanup need the exact send. A completed transfer
    /// from the same staged file to another chat is not its receipt.
    private static func receiptIndex(for entry: ShareHandoff.Entry, in record: ShareHandoff, model: AppModel) -> Int? {
        let path = record.id.uuidString + "/" + entry.file
        return model.transfers.firstIndex {
            $0.action == "copy" && $0.source == .shareInbox && $0.sourcePath.utf8.elementsEqual(path.utf8)
                && $0.destination == record.destination.location
                && $0.destinationDirectory.utf8.elementsEqual(record.destination.path.utf8)
                && $0.destinationName.utf8.elementsEqual(entry.file.utf8)
        }
    }

    /// An in-progress loop owns a mutable copy of its record across awaits.
    /// Don't prune it underneath that loop or discard the only confirmation.
    static func settleBeforeClear(_ model: AppModel) -> Bool {
        guard model.transfers.contains(where: { $0.source == .shareInbox }) else { return true }
        guard let inbox = model.shareInbox?.standardizedFileURL, !running.contains(inbox) else { return false }
        // records(in:) silently omits temporarily unreadable handoffs. Do not
        // clear the only evidence of success while such a record still exists.
        guard let files = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil),
              files.filter({ $0.pathExtension == "json" }).count == ShareHandoff.records(in: inbox).count else { return false }
        return removeFinished(model, inbox: inbox, clearingHistory: true)
    }

    /// Settle each confirmed send independently. Persist the smaller record
    /// first, so a crash during cleanup cannot resurrect a successful entry.
    /// Failed, cancelled, unknown and missing jobs keep their staged sources.
    @discardableResult
    static func removeFinished(_ model: AppModel, inbox: URL, clearingHistory: Bool = false) -> Bool {
        let root = Darwin.open(inbox.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return false }
        defer { Darwin.close(root) }
        var settled = true
        for var record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            guard isCurrent(record, in: inbox) else { settled = false; continue }
            var finished = IndexSet()
            var sent: [(name: String, version: LocalTransferVersion)] = []
            var recordedStop = false
            for index in record.entries.indices {
                let entry = record.entries[index]
                guard entry.started, DownloadDestination.isComponent(entry.file) else { continue }
                guard let row = receiptIndex(for: entry, in: record, model: model) else { continue }
                let job = model.transfers[row]
                if job.state == "completed" {
                    finished.insert(index)
                    // Historical successes can settle without a source version,
                    // but aren't proof that today's file was the one sent.
                    if entry.stopCode == nil, entry.stopCleared != true, job.code.isEmpty,
                       job.destinationExists != false, let version = job.sourceVersion {
                        sent.append((entry.file, version))
                    }
                } else if job.state == "failed" || job.state == "canceled" {
                    // The adapter may detect a definite stop after admission.
                    // Persist it before clearing its only evidence. Unknown
                    // failures still need recovery as possible sends.
                    let code = job.state == "canceled" && job.code.isEmpty ? "canceled" : job.code
                    if entry.stopCode == nil, let stop = stopCode(code, destinationExists: job.destinationExists) {
                        record.entries[index].stopCode = stop
                        recordedStop = true
                    }
                    if clearingHistory, record.entries[index].stopCode != nil, entry.stopCleared != true {
                        record.entries[index].stopCleared = true
                        recordedStop = true
                    }
                }
            }
            guard recordedStop || !finished.isEmpty else { continue }
            // Entry equality folds Unicode spellings; remove by the matched
            // index instead, preserving every other entry and its stop state.
            for index in finished.reversed() { record.entries.remove(at: index) }
            if record.entries.isEmpty {
                guard Darwin.unlinkat(root, record.recordURL(in: inbox).lastPathComponent, 0) == 0 else {
                    settled = false
                    continue
                }
            } else if (try? record.write(in: inbox)) == nil {
                settled = false
                continue
            }

            // Only unlink proven, unchanged regular files inside this UUID
            // directory. A name that is now a directory must never be walked.
            guard !sent.isEmpty, model.shareInbox?.standardizedFileURL == inbox.standardizedFileURL else { continue }
            let folder = WharfOpenLocalChild(root, record.id.uuidString, O_RDONLY | O_DIRECTORY)
            guard folder >= 0 else { continue }
            defer { Darwin.close(folder) }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: record.folder(in: inbox).path) else { continue }
            var removed = false
            for (name, version) in sent {
                var info = stat()
                guard !record.entries.contains(where: { $0.file.utf8.elementsEqual(name.utf8) }),
                      names.contains(where: { $0.utf8.elementsEqual(name.utf8) }),
                      Darwin.fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1,
                      DownloadDestination.version(of: info) == version else { continue }
                if Darwin.unlinkat(folder, name, 0) == 0 { removed = true }
            }
            // rmdir semantics: even an unlisted sibling keeps the folder alive.
            if removed, record.entries.isEmpty { _ = Darwin.unlinkat(root, record.id.uuidString, AT_REMOVEDIR) }
        }
        return settled
    }

}

extension AppModel {
    /// A hand-off that couldn't start (for example, signed out since) still
    /// shows in Transfers, so nothing disappears silently.
    fileprivate func noteShareFailure(name: String, record: ShareHandoff, error failure: EngineFailure) {
        let stopped = failure.code == ShareInbox.accountNotVerified.code
        let uncertain = failure.code == "unconfirmed" || failure.code == "send-unconfirmed"
        transfers.insert(TransferJob(
            id: UUID().uuidString,
            action: "copy",
            name: name,
            source: .shareInbox,
            sourcePath: record.id.uuidString + "/" + name,
            sourceLabel: title(for: .shareInbox),
            destination: record.destination.location,
            destinationDirectory: record.destination.path,
            destinationName: name,
            destinationLabel: stopped ? String(localized: "Telegram") : title(for: record.destination.location),
            state: failure.code == "canceled" ? "canceled" : "failed",
            bytes: 0,
            total: nil,
            message: stopped ? ShareInbox.accountNotVerified.message : failure.message,
            code: failure.code,
            sourcePresent: nil,
            destinationExists: uncertain ? nil : false,
            newNames: [],
            replace: false,
            destinationChat: stopped ? nil : record.destination.chatTitle,
            retryRestriction: .send
        ), at: 0)
        saveTransfers()
    }
}
