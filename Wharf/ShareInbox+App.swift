import Foundation

/// Telegram sends Save to Wharf handed to the app. Each file starts once, as
/// an ordinary Transfers job ("From Save to Wharf"); a file is marked started
/// before its send begins, so a relaunch never posts it twice.
@MainActor
enum ShareInbox {
    private static var running = false

    static func process(_ model: AppModel, inbox suppliedInbox: URL? = nil) async {
        guard !running, let inbox = suppliedInbox ?? SharedContainer.inbox else { return }
        running = true
        defer { running = false }
        for var record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            for index in record.entries.indices where !record.entries[index].started {
                record.entries[index].started = true
                // No send without the mark on disk.
                guard (try? record.write(in: inbox)) != nil else { break }
                let entry = record.entries[index]
                let destination = record.destination
                do {
                    try await model.startTransfer(action: "copy", name: entry.file, source: .shareInbox,
                                                  sourceDirectory: record.id.uuidString,
                                                  destination: destination.location, destinationDirectory: destination.path,
                                                  replace: false, destinationChat: destination.chatTitle)
                } catch {
                    model.noteShareFailure(name: entry.file, record: record, error: error)
                }
            }
        }
        // A crash may have happened after the durable attempt marker but
        // before a Transfers row was saved. Keep the source and expose the
        // uncertain attempt; never start it automatically a second time.
        for record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            for entry in record.entries where entry.started {
                let path = record.id.uuidString + "/" + entry.file
                if !model.transfers.contains(where: { $0.source == .shareInbox && $0.sourcePath == path }) {
                    model.noteShareFailure(name: entry.file, record: record,
                                           error: EngineFailure(code: "unconfirmed", message: "Couldn't Confirm Send", data: nil))
                }
            }
        }
        removeFinished(model, inbox: inbox)
    }

    private static func accepts(_ destination: ShareDestination, model: AppModel) -> Bool {
        destination.kind != .dropboxSample && !model.isDropboxSample(destination.location)
    }

    /// An attempt is not evidence of success. Failed, cancelled, unknown and
    /// missing jobs keep their staged source and record for recovery.
    static func removeFinished(_ model: AppModel, inbox: URL) {
        for record in ShareHandoff.records(in: inbox) where accepts(record.destination, model: model) {
            let succeeded = !record.entries.isEmpty && record.entries.allSatisfy { entry in
                guard entry.started else { return false }
                let path = record.id.uuidString + "/" + entry.file
                return model.transfers.first(where: { $0.source == .shareInbox && $0.sourcePath == path })?.state == "completed"
            }
            guard succeeded else { continue }
            try? FileManager.default.removeItem(at: record.folder(in: inbox))
            try? FileManager.default.removeItem(at: record.recordURL(in: inbox))
        }
    }

}

extension AppModel {
    /// A hand-off that couldn't start (for example, signed out since) still
    /// shows in Transfers, so nothing disappears silently.
    func noteShareFailure(name: String, record: ShareHandoff, error: Error) {
        let failure = error as? EngineFailure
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
            destinationLabel: title(for: record.destination.location),
            state: "failed",
            bytes: 0,
            total: nil,
            message: failure?.message ?? "",
            code: failure?.code ?? "other",
            sourcePresent: nil,
            destinationExists: false,
            newNames: [],
            replace: false,
            destinationChat: record.destination.chatTitle
        ), at: 0)
        saveTransfers()
    }
}
