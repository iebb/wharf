import Foundation

/// Telegram sends Save to Wharf handed to the app. Each file starts once, as
/// an ordinary Transfers job ("From Save to Wharf"); a file is marked started
/// before its send begins, so a relaunch never posts it twice.
@MainActor
enum ShareInbox {
    private static var running = false

    static func process(_ model: AppModel) async {
        guard !running, let inbox = SharedContainer.inbox else { return }
        running = true
        defer { running = false }
        for var record in ShareHandoff.records(in: inbox) {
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
        removeFinished(model, inbox: inbox)
    }

    /// Drops a hand-off once every file has started and none is still sending.
    private static func removeFinished(_ model: AppModel, inbox: URL) {
        for record in ShareHandoff.records(in: inbox) where record.entries.allSatisfy(\.started) {
            let prefix = record.id.uuidString + "/"
            let sending = model.transfers.contains {
                $0.source == .shareInbox && $0.sourcePath.hasPrefix(prefix) && ["waiting", "copying", "moving"].contains($0.state)
            }
            guard !sending else { continue }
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
