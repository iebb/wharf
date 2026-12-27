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

    static func process(_ model: AppModel, inbox suppliedInbox: URL? = nil,
                        signedInUserID: SessionLookup = { await $0.telegramAccount($1)?.userID }) async {
        guard let inbox = (suppliedInbox ?? model.shareInbox)?.standardizedFileURL,
              running.insert(inbox).inserted else { return }
        defer { running.remove(inbox) }
        for var record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            for index in record.entries.indices where !record.entries[index].started {
                guard !Task.isCancelled else { return }
                // Check each entry: a previous admission may have suspended
                // across a reconnect. Cancellation during lookup isn't an attempt.
                let destination = record.destination
                let matches = await accountMatches(destination, model: model, signedInUserID: signedInUserID)
                guard !Task.isCancelled else { return }
                record.entries[index].started = true
                // Commit both fields atomically before dispatch or publishing a
                // row. A crash in between must not turn a stop into a possible send.
                let stop: EngineFailure?
                if !matches { stop = accountNotVerified }
                else if !destination.canSendFiles { stop = denied }
                else { stop = nil }
                record.entries[index].stopCode = stop?.code
                guard (try? record.write(in: inbox)) != nil else { break }
                let entry = record.entries[index]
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
                                                  expectedTelegramAccountID: destination.chat?.accountID)
                } catch {
                    if let failure = error as? EngineFailure, isDefiniteStop(failure.code) {
                        record.entries[index].stopCode = failure.code
                        // If this fails, settlement retries before clearing the row.
                        try? record.write(in: inbox)
                    }
                    model.noteShareFailure(name: entry.file, record: record, error: error)
                }
            }
        }
        // Recover from a crash before saving Transfers, or Clear Finished.
        // Only an explicit stop proves non-dispatch. Never infer it from the
        // current account for a previously attempted file.
        for record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            for entry in record.entries where entry.started && entry.stopCleared != true {
                if receipt(for: entry, in: record, model: model) == nil {
                    model.noteShareFailure(name: entry.file, record: record, error: recoveryFailure(entry.stopCode))
                }
            }
        }
        removeFinished(model, inbox: inbox)
    }

    fileprivate static let accountNotVerified = EngineFailure(code: "send-account-unverified",
                                                            message: TelegramProblem(kind: .accountNotVerified).message(), data: nil)

    private static let denied = EngineFailure(code: "denied", message: TelegramProblem(kind: .readOnly).message(), data: nil)

    private static func isDefiniteStop(_ code: String) -> Bool {
        code == accountNotVerified.code || code == "send-preparation-failed"
    }

    private static func recoveryFailure(_ code: String?) -> EngineFailure {
        if code == accountNotVerified.code { return accountNotVerified }
        if code == denied.code { return denied }
        if code == "send-preparation-failed" { return EngineFailure(code: "send-preparation-failed", message: "", data: nil) }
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

    /// Both recovery and cleanup need the exact send. A completed transfer
    /// from the same staged file to another chat is not its receipt.
    private static func receipt(for entry: ShareHandoff.Entry, in record: ShareHandoff, model: AppModel) -> TransferJob? {
        let path = record.id.uuidString + "/" + entry.file
        return model.transfers.first {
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
        let fm = FileManager.default
        var settled = true
        for var record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            var finished: [ShareHandoff.Entry] = []
            var recordedStop = false
            for index in record.entries.indices {
                let entry = record.entries[index]
                guard entry.started, DownloadDestination.isComponent(entry.file) else { continue }
                guard let job = receipt(for: entry, in: record, model: model) else { continue }
                if job.state == "completed" {
                    finished.append(entry)
                } else if job.state == "failed" {
                    // The adapter may detect a definite stop after admission.
                    // Persist it before clearing its only evidence. Unknown
                    // failures still need recovery as possible sends.
                    if entry.stopCode == nil, isDefiniteStop(job.code) {
                        record.entries[index].stopCode = job.code
                        recordedStop = true
                    }
                    if clearingHistory, record.entries[index].stopCode != nil, entry.stopCleared != true {
                        record.entries[index].stopCleared = true
                        recordedStop = true
                    }
                }
            }
            guard recordedStop || !finished.isEmpty else { continue }
            record.entries.removeAll { finished.contains($0) }
            do {
                if record.entries.isEmpty {
                    try fm.removeItem(at: record.recordURL(in: inbox))
                    try? fm.removeItem(at: record.folder(in: inbox))
                } else {
                    try record.write(in: inbox)
                    if let folder = DownloadDestination.directoryURL(root: inbox, path: record.id.uuidString) {
                        for entry in finished { try? fm.removeItem(at: folder.appendingPathComponent(entry.file)) }
                    }
                }
            } catch {
                settled = false
            }
        }
        return settled
    }

}

extension AppModel {
    /// A hand-off that couldn't start (for example, signed out since) still
    /// shows in Transfers, so nothing disappears silently.
    func noteShareFailure(name: String, record: ShareHandoff, error: Error) {
        let failure = error as? EngineFailure
        let stopped = failure?.code == ShareInbox.accountNotVerified.code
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
            state: "failed",
            bytes: 0,
            total: nil,
            message: stopped ? ShareInbox.accountNotVerified.message : (failure?.message ?? ""),
            code: failure?.code ?? "other",
            sourcePresent: nil,
            destinationExists: failure?.code == "unconfirmed" ? nil : false,
            newNames: [],
            replace: false,
            destinationChat: stopped ? nil : record.destination.chatTitle,
            retryRestriction: .send
        ), at: 0)
        saveTransfers()
    }
}
