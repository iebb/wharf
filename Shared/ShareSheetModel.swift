import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A name clash at the destination, answered with the app's copy-conflict prompt.
struct ShareConflict: Identifiable {
    let id = UUID()
    let name: String
    let proposedName: String
    let collision: ShareReplacement.Collision
    var canReplace: Bool { collision.approval != nil }
}

@MainActor
final class ShareSheetModel: ObservableObject {
    @Published private(set) var items: [ShareItem] = []
    @Published private(set) var loading = true
    @Published private(set) var session = ShareSession(itemIDs: [])
    @Published private(set) var destination: ShareDestination?
    @Published var conflict: ShareConflict?
    @Published var confirmSend = false
    private var confirmation: (target: ShareDestination, items: [ShareItem])?
    var sendNames: [String] { confirmation?.items.map(\.name) ?? [] }
    @Published private(set) var savedDestination: ShareDestination?
    /// A save or Stop still finishing; Save waits for it.
    @Published private(set) var busy = false
    @Published private(set) var stopping = false

    let backend: ShareBackend
    private let finish: (_ completed: Bool) -> Void
    private var work: Task<Void, Never>?
    private var conflictAnswer: CheckedContinuation<ConflictAnswer, Never>?

    typealias ConflictAnswer = FileConflictSheet.Answer

    init(backend: ShareBackend, items: [ShareItem]? = nil, finish: @escaping (_ completed: Bool) -> Void) {
        self.backend = backend
        self.finish = finish
        destination = backend.initialDestination()
        if let items { setItems(items) }
    }

    func setItems(_ items: [ShareItem]) {
        showLoaded(items)
        loading = false
    }

    /// The items copied so far, listed while the rest still copy. Save stays
    /// off until `setItems` gives the full list.
    func showLoaded(_ items: [ShareItem]) {
        guard loading else { return }
        self.items = items
        session = ShareSession(itemIDs: items.map(\.id), unreadable: Set(items.filter { $0.file == nil }.map(\.id)))
    }

    var totalSize: Int64? {
        let sizes = items.filter { $0.file != nil }.map(\.size)
        guard !sizes.isEmpty, !sizes.contains(where: { $0 == nil }) else { return nil }
        return sizes.compactMap { $0 }.reduce(0, +)
    }

    var noneReadable: Bool { !loading && session.unreadableCount == items.count }

    var intakeNotice: String? {
        guard !loading, !noneReadable, session.unreadableCount > 0 else { return nil }
        return ShareText.intakeNotice(unreadable: session.unreadableCount, total: items.count)
    }

    var readErrorTitle: String {
        items.count == 1 ? String(localized: "Couldn’t Read This Item") : String(localized: "Couldn’t Read These Items")
    }

    var readErrorDetail: String {
        items.count == 1 ? String(localized: "Try sharing it again from the original app.")
                         : String(localized: "Try sharing them again from the original app.")
    }

    // MARK: Bar and primary button

    var cancelTitle: LocalizedStringKey? {
        if noneReadable { return nil }
        switch session.phase {
        case .ready: return session.savedCount > 0 ? "Close" : "Cancel"
        case .partlyFailed: return "Close"
        case .saving: return stopping ? "Stopping…" : "Stop"
        case .saved, .continuing: return nil
        }
    }

    func cancelTapped() {
        if session.phase == .saving { stop(); return }
        work?.cancel()
        finish(false)
    }

    var primaryTitle: String {
        if noneReadable { return String(localized: "Close") }
        switch session.phase {
        case .ready: return destination?.isTelegram == true ? String(localized: "Send") : String(localized: "Save")
        case .saving:
            let progress = session.progress ?? (1, max(1, items.count))
            return ShareText.saving(progress.index, of: progress.count)
        case .saved, .continuing: return String(localized: "Done")
        case .partlyFailed:
            guard session.showsTryAgain else { return String(localized: "Done") }
            return destination?.isTelegram == true ? String(localized: "Send") : String(localized: "Try Again")
        }
    }

    var primaryEnabled: Bool {
        guard !loading, !busy, !confirmSend else { return false }
        if noneReadable { return true }
        switch session.phase {
        case .saving: return false
        case .saved, .continuing: return true
        case .partlyFailed where !session.showsTryAgain: return true
        case .ready, .partlyFailed:
            guard let destination else { return false }
            return !session.pending.isEmpty && (destination.isTelegram ? destination.canSendFiles : destination.kind != .telegram)
        }
    }

    func primaryTapped() {
        guard primaryEnabled else { return }
        if noneReadable { finish(false); return }
        switch session.phase {
        case .saved: finish(session.savedCount > 0)
        case .continuing: finish(true)
        case .partlyFailed where !session.showsTryAgain: finish(false)
        case .saving: break
        case .ready, .partlyFailed:
            guard let destination else { return }
            if destination.isTelegram {
                let ids = session.pending
                let chosen = items.filter { ids.contains($0.id) }
                guard chosen.count == ids.count, chosen.allSatisfy({ $0.file != nil }) else { return }
                confirmation = (destination, chosen)
                confirmSend = true
            } else {
                save(to: destination)
            }
        }
    }

    // MARK: Saving

    private func save(to target: ShareDestination) {
        guard work == nil, !target.isTelegram else { return }
        busy = true
        work = Task { [weak self] in
            await self?.run(to: target)
            self?.work = nil
            self?.stopping = false
            self?.busy = false
        }
    }

    private func run(to target: ShareDestination) async {
        let candidates = session.pending
        guard !candidates.isEmpty else { return }
        // Decide conflicts before committing any choices. Cancel Transfer
        // abandons this plan, not the receipts from an earlier attempt.
        var plan: [(item: ShareItem, name: String, approval: ShareReplacement?)] = []
        var skipped: [UUID] = []
        var reserved: Set<String>
        do { reserved = try await backend.existingNames(in: target) }
        catch is ShareDestinationChanged { destination = nil; return }
        catch { reserved = [] }
        let existing = reserved
        for id in candidates {
            guard !Task.isCancelled, let item = items.first(where: { $0.id == id }), item.file != nil else { return }
            if reserved.contains(item.name) {
                let proposed = NameRules.keepBothName(original: item.name, existing: reserved)
                let collision: ShareReplacement.Collision
                let planned = plan.contains { $0.name.caseInsensitiveCompare(item.name) == .orderedSame }
                if !existing.contains(item.name) || planned {
                    collision = .reserved
                } else {
                    switch target.location {
                    case .local, .folder:
                        collision = ShareReplacement.inspect(item.name, in: backend.replacementDirectory(in: target))
                    case .connection, .shareInbox:
                        collision = .unverified
                    }
                }
                let answer = await ask(ShareConflict(name: item.name, proposedName: proposed, collision: collision))
                switch answer {
                case .replace:
                    guard let approval = collision.approval else { return }
                    plan.append((item, item.name, approval))
                case .keepBoth: plan.append((item, proposed, nil)); reserved.insert(proposed)
                case .skip: skipped.append(id)
                case .cancel: return
                }
            } else {
                plan.append((item, item.name, nil))
                reserved.insert(item.name)
            }
        }
        guard !Task.isCancelled else { return }
        for id in skipped { session.skipped(id) }
        guard !plan.isEmpty else { savedDestination = target; session.complete(); return }
        _ = session.begin(plan.map(\.item.id))
        var remembered = false
        for step in plan {
            if Task.isCancelled { session.stop(); return }
            let item = step.item
            session.started(item.id)
            do {
                try await backend.save(item, as: step.name, replacing: step.approval, to: target) { [weak self] done, total in
                    self?.session.progressed(item.id, done: done, total: total ?? item.size)
                }
                session.finished(item.id, receipt: .init(name: step.name, destination: target))
                if !remembered {
                    savedDestination = target
                    backend.remember(target)
                    remembered = true
                }
            } catch is ShareDestinationChanged {
                destination = nil
                session.stop()
                return
            } catch is ShareReplacement.Changed {
                session.failed(item.id, reason: String(localized: "“\(step.name)” Has Changed") + "\n"
                               + String(localized: "Check the file in the destination folder before replacing it."))
            } catch is CancellationError {
                session.stop()
                return
            } catch {
                let code = (error as? EngineFailure)?.code ?? "other"
                switch code {
                case "send-unconfirmed": session.couldNotConfirm(item.id)
                case "save-unconfirmed": session.couldNotConfirmSave(item.id)
                default: session.failed(item.id, reason: ShareText.failureReason(code: code))
                }
            }
        }
        savedDestination = target
        session.complete()
    }

    func stop() {
        guard session.phase == .saving else { return }
        stopping = true
        work?.cancel()
    }

    func cancelTelegramSend() {
        confirmation = nil
        confirmSend = false
    }

    /// The explicit Send action consumes one confirmation, for exactly the
    /// destination and eligible files shown. Handoff is not delivery.
    func confirmTelegramSend() {
        let request = confirmation
        cancelTelegramSend()
        guard let request, let destination, destination.canSendFiles, request.target == destination,
              request.items.map(\.id) == session.pending, !request.items.isEmpty else { return }
        // The account, chat or its posting rights can change during confirmation.
        guard backend.currentChoice(request.target) == request.target else {
            self.destination = nil
            return
        }
        let ids = request.items.map(\.id)
        savedDestination = request.target
        do {
            try backend.handOff(request.items, to: request.target)
            backend.remember(request.target)
            session.handOff(ids)
        } catch {
            for id in ids { session.failed(id, reason: ShareText.failureReason(code: "other")) }
            session.complete()
        }
    }

    private func ask(_ conflict: ShareConflict) async -> ConflictAnswer {
        await withCheckedContinuation { continuation in
            conflictAnswer = continuation
            self.conflict = conflict
        }
    }

    func answer(_ answer: ConflictAnswer) {
        conflict = nil
        conflictAnswer?.resume(returning: answer)
        conflictAnswer = nil
    }

    // MARK: Notes

    /// A destination-wide claim is true only if every item went there.
    var mixedSummary: String? {
        guard let target = savedDestination, session.skippedCount > 0 || session.unreadableCount > 0
                || session.receipts.values.contains(where: { $0.destination != target }) else { return nil }
        return ShareText.resultCounts(session)
    }

    var failureNote: String? {
        guard session.phase == .partlyFailed, let target = savedDestination else { return nil }
        if session.uncertainSaveCount > 0 { return String(localized: "Check the folder before saving this file again.") }
        if session.unconfirmed.isEmpty, let mixedSummary { return mixedSummary }
        let unconfirmed = session.retryable.isEmpty && session.unconfirmed.count == 1
            ? items.first { $0.id == session.unconfirmed[0] }?.name : nil
        return ShareText.failureNote(failed: session.notSavedCount, saved: session.savedCount, destination: target, unconfirmedName: unconfirmed)
    }

    /// Published outcomes only. Individual progress updates never move focus.
    var outcomeAnnouncement: String? {
        switch session.phase {
        case .ready, .saving: return nil
        case .partlyFailed: return failureNote
        case .saved:
            if let mixedSummary { return mixedSummary }
            guard let target = savedDestination else { return nil }
            return ShareText.savedTitle(target) + ", " + ShareText.savedDetail(count: session.savedCount, destination: target)
        case .continuing:
            return [String(localized: "Continuing in Wharf"), String(localized: "Open Wharf to see progress in Transfers."), mixedSummary]
                .compactMap { $0 }.joined(separator: " ")
        }
    }

    var destinationNote: String? {
        guard let destination else { return String(localized: "The previous destination changed or is unavailable. Choose where to save.") }
        return ShareText.destinationNote(destination)
    }

    func choose(_ destination: ShareDestination) {
        guard !busy, session.phase == .ready || session.phase == .partlyFailed else { return }
        cancelTelegramSend()
        // The picker may still be showing a row from before an edit in Wharf.
        self.destination = backend.currentChoice(destination)
    }
}

/// Copies what the share sheet offers into the extension's temporary folder.
enum ShareItemLoader {
    static let accepted: [UTType] = [.fileURL, .image, .movie, .audio, .pdf, .data]

    /// Copies one item at a time; `loaded` gets the list so far after each copy.
    static func load(_ providers: [NSItemProvider],
                     loaded: @escaping @MainActor @Sendable ([ShareItem]) -> Void = { _ in }) async -> [ShareItem] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SaveToWharf-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var items: [ShareItem] = []
        var used: Set<String> = []
        for (index, provider) in providers.enumerated() {
            if Task.isCancelled { break }
            guard let copied = await copy(provider, into: folder.appendingPathComponent("\(index)", isDirectory: true)) else {
                let name = leaf(provider.suggestedName) ?? ""
                items.append(ShareItem(name: name, size: nil, file: nil, kind: ShareItem.kind(for: name)))
                await loaded(items)
                continue
            }
            var name = copied.lastPathComponent
            if used.contains(name) { name = NameRules.keepBothName(original: name, existing: used) }
            used.insert(name)
            let size = (try? copied.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            items.append(ShareItem(name: name, size: size, file: copied, kind: ShareItem.kind(for: name)))
            await loaded(items)
        }
        if Task.isCancelled || !items.contains(where: { $0.file != nil }) { try? FileManager.default.removeItem(at: folder) }
        return items
    }

    /// A provider's suggestion is a display name, not a relative path.
    private static func leaf(_ suggestion: String?) -> String? {
        guard let suggestion else { return nil }
        let name = suggestion.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
        return NameRules.problem(for: name) == nil ? name : nil
    }

    private static func stage(_ url: URL, name: String, in folder: URL) -> URL? {
        guard url.isFileURL, NameRules.problem(for: name) == nil,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let target = folder.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: url, to: target)
            return target
        } catch {
            return nil
        }
    }

    private static func copy(_ provider: NSItemProvider, into folder: URL) async -> URL? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Files and file URLs keep their own names.
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           let url = await fileURL(provider), url.isFileURL {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            if let name = leaf(url.lastPathComponent), let target = stage(url, name: name, in: folder) { return target }
        }
        guard let type = provider.registeredContentTypes.first(where: { type in accepted.contains { type.conforms(to: $0) } && type != .fileURL }) else { return nil }
        let suggestedName = leaf(provider.suggestedName)
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                guard error == nil, let url, var name = suggestedName ?? leaf(url.lastPathComponent) else {
                    continuation.resume(returning: nil)
                    return
                }
                let ext = url.pathExtension.isEmpty ? type.preferredFilenameExtension : url.pathExtension
                if (name as NSString).pathExtension.isEmpty, let ext, !ext.isEmpty { name += "." + ext }
                // The provider can retract its URL when this callback returns.
                continuation.resume(returning: stage(url, name: name, in: folder))
            }
        }
    }

    private static func fileURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, error in continuation.resume(returning: error == nil ? url : nil) }
        }
    }
}
