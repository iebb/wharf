import Foundation
import WharfTelegram

/// One instance per authenticated browse session. Only a deliberate retry can
/// reopen a throttled directory; redrawing or returning to it never does so.
@MainActor
final class TelegramDirectoryRequests {
    struct Page: Hashable {
        let scope: TelegramChatListScope
        var after: TelegramChatListCursor? = nil
        var refresh = false
    }

    private struct Flight<Key, Value: Sendable> {
        let key: Key
        let task: Task<Value, Error>
    }
    private var active: Flight<Page, TelegramChatListSnapshot>?
    private var discovery: Flight<Bool, [TelegramDialogFilter]>?
    private var definitions: [TelegramDialogFilter]?
    private var invalid = false
    private let now: () -> Date
    private(set) var wait: TelegramProblem?
    private(set) var snapshots: [TelegramChatListScope: TelegramChatListSnapshot] = [:]

    init(now: @escaping () -> Date = { Date() }) { self.now = now }

    func invalidate() {
        invalid = true
        active?.task.cancel()
        discovery?.task.cancel()
        active = nil
        discovery = nil
        snapshots = [:]
        definitions = nil
        wait = nil
    }

    private func check(retry: Bool) throws {
        try Task.checkCancellation()
        guard !invalid else { throw CancellationError() }
        if let wait, let until = wait.waitUntil {
            guard retry, now() >= until else { throw wait }
            self.wait = nil
        }
    }

    private func capture(_ error: Error) -> Error {
        guard !invalid else { return CancellationError() }
        let reason = TelegramProblem.from(error, now: now())
        guard let deadline = reason.waitUntil else { return error }
        if let previous = wait, let old = previous.waitUntil, old >= deadline { return previous }
        wait = reason
        return reason
    }

    /// A metadata request may run alongside the ordinary list. No polling.
    func folders(refresh: Bool, retry: Bool, load: @escaping @MainActor () async throws -> [TelegramDialogFilter]) async throws -> [TelegramDialogFilter] {
        if !refresh, let definitions, !invalid { return definitions }
        if let discovery { return try await discovery.task.value }
        try check(retry: retry)
        let task = Task { @MainActor in
            defer { self.discovery = nil }
            do {
                try self.check(retry: false)
                let fresh = try await load()
                try Task.checkCancellation()
                guard !self.invalid else { throw CancellationError() }
                self.definitions = fresh
                return fresh
            } catch { throw self.capture(error) }
        }
        discovery = Flight(key: refresh, task: task)
        return try await task.value
    }

    /// At most one page is in flight. Distinct tabs project the resulting
    /// shared pages in the service. Never append a cumulative snapshot.
    func page(_ request: Page, retry: Bool, isCurrent: @escaping @MainActor () -> Bool = { true },
              load: @escaping @MainActor () async throws -> TelegramChatListSnapshot) async throws -> TelegramChatListSnapshot {
        while let active {
            if request == active.key { return try await active.task.value }
            _ = await active.task.result
            try Task.checkCancellation()
        }
        guard isCurrent() else { throw CancellationError() }
        try check(retry: retry)
        let task = Task { @MainActor in
            defer { self.active = nil }
            do {
                try self.check(retry: false)
                let page = try await load()
                try Task.checkCancellation()
                guard !self.invalid else { throw CancellationError() }
                if request.refresh {
                    // A pull in Archive must not evict the ordinary list, or vice versa.
                    self.snapshots = self.snapshots.filter { scope, _ in
                        (request.scope == .archived && scope == .main) || (request.scope != .archived && scope == .archived)
                    }
                }
                self.snapshots[request.scope] = page
                return page
            } catch { throw self.capture(error) }
        }
        active = Flight(key: request, task: task)
        return try await task.value
    }
}
