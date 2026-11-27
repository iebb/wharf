import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A name clash at the destination, answered with the app's copy-conflict prompt.
struct ShareConflict: Identifiable {
    let id = UUID()
    let name: String
    let proposedName: String
    let canReplace: Bool
}

@MainActor
final class ShareSheetModel: ObservableObject {
    @Published private(set) var items: [ShareItem] = []
    @Published private(set) var loading = true
    @Published private(set) var session = ShareSession(itemIDs: [])
    @Published var destination: ShareDestination
    @Published var conflict: ShareConflict?
    @Published var confirmSend = false
    /// The item names the confirmation lists, captured when Send is tapped.
    @Published private(set) var sendNames: [String] = []
    @Published private(set) var savedDestination: ShareDestination?
    /// A save or Stop still finishing; Save waits for it.
    @Published private(set) var busy = false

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
        self.items = items
        session = ShareSession(itemIDs: items.map(\.id))
        loading = false
    }

    var totalSize: Int64? {
        let sizes = items.map(\.size)
        guard !sizes.isEmpty, !sizes.contains(where: { $0 == nil }) else { return nil }
        return sizes.compactMap { $0 }.reduce(0, +)
    }

    // MARK: Bar and primary button

    var cancelTitle: LocalizedStringKey? {
        switch session.phase {
        case .ready, .partlyFailed: "Cancel"
        case .saving: "Stop"
        case .saved, .continuing: nil
        }
    }

    func cancelTapped() {
        if session.phase == .saving { stop() } else { finish(false) }
    }

    var primaryTitle: String {
        switch session.phase {
        case .ready: return destination.isTelegram ? String(localized: "Send") : String(localized: "Save")
        case .saving:
            let progress = session.progress ?? (1, max(1, items.count))
            return ShareText.saving(progress.index, of: progress.count)
        case .saved, .continuing: return String(localized: "Done")
        case .partlyFailed: return session.showsTryAgain ? String(localized: "Try Again") : String(localized: "Done")
        }
    }

    var primaryEnabled: Bool {
        switch session.phase {
        case .ready: !loading && !busy && !items.isEmpty && !destination.isKnownReadOnly && !session.pending.isEmpty
        case .saving: false
        default: true
        }
    }

    func primaryTapped() {
        switch session.phase {
        case .ready:
            if destination.isTelegram {
                sendNames = session.pending.compactMap { id in items.first { $0.id == id }?.name }
                confirmSend = true
            } else {
                save()
            }
        case .partlyFailed where session.showsTryAgain:
            save()
        case .saving:
            break
        default:
            finish(true)
        }
    }

    // MARK: Saving

    func save() {
        guard work == nil else { return }
        let target = destination
        busy = true
        work = Task { [weak self] in
            await self?.run(to: target)
            self?.work = nil
            self?.busy = false
        }
    }

    private func run(to target: ShareDestination) async {
        let candidates = session.pending
        guard !candidates.isEmpty else { return }
        // Conflicts are decided first, one at a time, as in the app.
        var plan: [(id: UUID, name: String, replace: Bool)] = []
        var reserved = (try? await backend.existingNames(in: target)) ?? []
        let existing = reserved
        for id in candidates {
            guard let item = items.first(where: { $0.id == id }) else { continue }
            if reserved.contains(item.name) {
                let proposed = NameRules.keepBothName(original: item.name, existing: reserved)
                let answer = await ask(ShareConflict(name: item.name, proposedName: proposed, canReplace: existing.contains(item.name)))
                switch answer {
                case .replace: plan.append((id, item.name, true))
                case .keepBoth: plan.append((id, proposed, false)); reserved.insert(proposed)
                case .skip: continue
                case .cancel: return
                }
            } else {
                plan.append((id, item.name, false))
                reserved.insert(item.name)
            }
        }
        guard !plan.isEmpty else { return }
        backend.remember(target)
        _ = session.begin(plan.map(\.id))
        for step in plan {
            if Task.isCancelled { break }
            guard let item = items.first(where: { $0.id == step.id }) else { continue }
            session.started(step.id)
            do {
                try await backend.save(item, as: step.name, replace: step.replace, to: target) { [weak self] done, total in
                    self?.session.progressed(step.id, done: done, total: total ?? item.size)
                }
                session.finished(step.id)
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled { break }
                let code = (error as? EngineFailure)?.code ?? "other"
                if code == "send-unconfirmed" { session.couldNotConfirm(step.id) }
                else { session.failed(step.id, reason: ShareText.failureReason(code: code)) }
            }
        }
        if Task.isCancelled { session.stop(); return }
        savedDestination = target
        session.complete()
    }

    func stop() {
        work?.cancel()
        session.stop()
    }

    /// After the Telegram confirmation: Wharf sends these, so the sheet says
    /// Continuing in Wharf and never Sent.
    func confirmTelegramSend() {
        let ids = session.pending
        let chosen = items.filter { ids.contains($0.id) }
        do {
            try backend.handOff(chosen, to: destination)
            backend.remember(destination)
            savedDestination = destination
            session.handOff(ids)
        } catch {
            for id in ids { session.failed(id, reason: ShareText.failureReason(code: "other")) }
            savedDestination = destination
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

    var failureNote: String? {
        guard session.phase == .partlyFailed, let target = savedDestination else { return nil }
        let unconfirmed = session.retryable.isEmpty && session.unconfirmed.count == 1
            ? items.first { $0.id == session.unconfirmed[0] }?.name : nil
        return ShareText.failureNote(failed: session.notSavedCount, saved: session.savedCount, destination: target, unconfirmedName: unconfirmed)
    }

    var destinationNote: String? {
        if let note = ShareText.destinationNote(destination) { return note }
        return nil
    }

    func choose(_ destination: ShareDestination) {
        guard session.phase == .ready || session.phase == .partlyFailed else { return }
        self.destination = destination
    }
}

/// Copies what the share sheet offers into the extension's temporary folder.
enum ShareItemLoader {
    static let accepted: [UTType] = [.fileURL, .image, .movie, .audio, .pdf, .data]

    static func load(_ providers: [NSItemProvider]) async -> [ShareItem] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SaveToWharf-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var items: [ShareItem] = []
        var used: Set<String> = []
        for (index, provider) in providers.enumerated() {
            guard let copied = await copy(provider, into: folder.appendingPathComponent("\(index)", isDirectory: true)) else { continue }
            var name = copied.lastPathComponent
            if used.contains(name) { name = NameRules.keepBothName(original: name, existing: used) }
            used.insert(name)
            let size = (try? copied.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            items.append(ShareItem(name: name, size: size, file: copied, kind: ShareItem.kind(for: name)))
        }
        return items
    }

    private static func copy(_ provider: NSItemProvider, into folder: URL) async -> URL? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Files and file URLs keep their own names.
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           let url = await fileURL(provider), url.isFileURL {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let target = folder.appendingPathComponent(url.lastPathComponent)
            if (try? FileManager.default.copyItem(at: url, to: target)) != nil { return target }
        }
        guard let type = provider.registeredContentTypes.first(where: { type in accepted.contains { type.conforms(to: $0) } && type != .fileURL }) else { return nil }
        let suggestedName = provider.suggestedName
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                guard let url else { continuation.resume(returning: nil); return }
                var name = url.lastPathComponent
                if let suggested = suggestedName, !suggested.isEmpty {
                    let ext = (name as NSString).pathExtension
                    name = (suggested as NSString).pathExtension.isEmpty && !ext.isEmpty ? suggested + "." + ext : suggested
                }
                let target = folder.appendingPathComponent(name)
                do {
                    try FileManager.default.copyItem(at: url, to: target)
                    continuation.resume(returning: target)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func fileURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}
