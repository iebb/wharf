import Foundation
import Testing
import WharfTelegram
@testable import Wharf

@MainActor
struct TelegramDirectoryRequestsTests {
    private let main = TelegramDirectoryRequests.Page(scope: .main)
    private let folder = TelegramDialogFilter(id: 2, title: "Kites", categories: .groups)
    private let known = TelegramChatListSnapshot(items: [
        TelegramChat(peer: .init(kind: .basicGroup, id: 17), kind: .group, title: "Kite Club",
                     isArchived: false, isForum: false, isProtected: false, canSendMedia: true)
    ], next: nil, total: 1)

    // Return only once the loader has actually started. Task.immediate lets a
    // second MainActor caller join before we deliver the first caller's reply.
    private func pending<Value: Sendable>(
        _ request: @escaping @MainActor (@escaping @MainActor () async throws -> Value) async throws -> Value
    ) async throws -> (Task<Value, Error>, CheckedContinuation<Value, Error>) {
        let (started, signal) = AsyncStream<CheckedContinuation<Value, Error>>.makeStream()
        let task = Task { @MainActor in
            defer { signal.finish() }
            return try await request {
                try await withCheckedThrowingContinuation { signal.yield($0) }
            }
        }
        var iterator = started.makeAsyncIterator()
        let reply = await iterator.next()
        return (task, try #require(reply))
    }

    private func unexpectedLoad<Value: Sendable>() async throws -> Value {
        Issue.record("Unexpected directory load")
        throw TelegramError.timeout
    }

    @Test func simultaneousFolderRefreshesShareOneLoadAndCacheItsResult() async throws {
        let gate = TelegramDirectoryRequests()
        let (first, reply) = try await pending { load in
            try await gate.folders(refresh: true, retry: false, load: load)
        }
        let second = Task.immediate { @MainActor in
            try await gate.folders(refresh: true, retry: false, load: self.unexpectedLoad)
        }
        reply.resume(returning: [folder])
        #expect(try await first.value == [folder])
        #expect(try await second.value == [folder])
        let cached = try await gate.folders(refresh: false, retry: false, load: unexpectedLoad)
        #expect(cached == [folder])
    }

    @Test func pageWaitSurvivesTabChangesAndForegroundReentryWithoutDrift() async throws {
        var now = Date(timeIntervalSinceReferenceDate: 100)
        let gate = TelegramDirectoryRequests { now }
        let deadline = now.addingTimeInterval(60)
        let wait = TelegramProblem(kind: .wait(until: deadline))
        _ = try await gate.page(main, retry: false) { self.known }
        _ = try await gate.folders(refresh: false, retry: false) { [self.folder] }
        let (refresh, reply) = try await pending { load in
            try await gate.page(.init(scope: .main, refresh: true), retry: false, load: load)
        }
        let queued = Task.immediate { @MainActor in
            try await gate.page(.init(scope: .archived), retry: false, load: self.unexpectedLoad)
        }
        reply.resume(throwing: TelegramError.floodWait(seconds: 60))
        await #expect(throws: wait) { _ = try await refresh.value }
        await #expect(throws: wait) { _ = try await queued.value }

        now = deadline.addingTimeInterval(-0.25)
        await #expect(throws: wait) { _ = try await gate.page(main, retry: true, load: unexpectedLoad) }
        await #expect(throws: wait) { _ = try await gate.folders(refresh: true, retry: true, load: unexpectedLoad) }
        let reason = try #require(gate.wait)
        #expect(TelegramProblem.from(reason, now: now).waitUntil == deadline)

        for time in [now, deadline, deadline.addingTimeInterval(600)] {
            now = time
            for scope in [TelegramChatListScope.folder(folder), .archived, .main] {
                await #expect(throws: wait) {
                    _ = try await gate.page(.init(scope: scope), retry: false, load: unexpectedLoad)
                }
            }
            await #expect(throws: wait) { _ = try await gate.folders(refresh: true, retry: false, load: unexpectedLoad) }
            let cached = try await gate.folders(refresh: false, retry: false, load: unexpectedLoad)
            #expect(cached == [folder])
            #expect(gate.snapshots[.main]?.items == known.items)
            #expect(gate.wait?.waitUntil == deadline)
        }
    }

    @Test func supersededSelectionCannotStartAfterAnUnrelatedRequest() async throws {
        let gate = TelegramDirectoryRequests()
        let (first, reply) = try await pending { load in
            try await gate.page(self.main, retry: false, load: load)
        }
        var current = true
        let next = Task.immediate { @MainActor in
            try await gate.page(.init(scope: .archived), retry: false, isCurrent: { current }, load: self.unexpectedLoad)
        }
        current = false
        reply.resume(returning: known)
        _ = try await first.value
        await #expect(throws: CancellationError.self) { _ = try await next.value }
        _ = try await gate.page(.init(scope: .archived, refresh: true), retry: true) { self.known }
        #expect(gate.snapshots[.main]?.items == known.items)
        _ = try await gate.page(.init(scope: .main, refresh: true), retry: true) { self.known }
        #expect(gate.snapshots[.archived]?.items == known.items)
    }

    @Test func metadataWaitAllowsOneSharedManualPageRetryAtExpiry() async throws {
        var now = Date(timeIntervalSinceReferenceDate: 100)
        let gate = TelegramDirectoryRequests { now }
        let deadline = now.addingTimeInterval(30)
        let wait = TelegramProblem(kind: .wait(until: deadline))
        await #expect(throws: wait) {
            _ = try await gate.folders(refresh: false, retry: false) { throw TelegramError.floodWait(seconds: 30) }
        }
        now = deadline
        await #expect(throws: wait) { _ = try await gate.page(main, retry: false, load: unexpectedLoad) }
        let (first, reply) = try await pending { load in
            try await gate.page(self.main, retry: true, load: load)
        }
        let second = Task.immediate { @MainActor in
            try await gate.page(self.main, retry: true, load: self.unexpectedLoad)
        }
        reply.resume(returning: known)
        #expect(try await first.value.items == known.items)
        #expect(try await second.value.items == known.items)
        #expect(gate.snapshots[.main]?.items == known.items)
        #expect(gate.wait == nil)
    }

    @Test func reentryReusesWaitButInvalidationRetiresTheSession() async throws {
        let cache = TelegramCache()
        let id = UUID()
        let session = try #require(cache.browseSession(id, account: "101"))
        let gate = cache.directory(session)
        let wait = TelegramProblem(kind: .wait(until: .distantFuture))
        await #expect(throws: wait) { _ = try await gate.folders(refresh: true, retry: false) { throw wait } }
        let returning = try #require(cache.browseSession(id, account: "101"))
        #expect(cache.directory(returning).wait == wait)
        await #expect(throws: wait) { _ = try await cache.directory(returning).page(main, retry: false, load: unexpectedLoad) }

        cache.invalidateFolderSession(id)
        #expect(gate.wait == nil)
        let next = try #require(cache.browseSession(id, account: "101"))
        let fresh = cache.directory(next)
        #expect(fresh !== gate)
        #expect(fresh.wait == nil)
        await #expect(throws: CancellationError.self) {
            _ = try await cache.directory(session).page(main, retry: true, load: unexpectedLoad)
        }
        #expect(cache.directory(next) === fresh)
    }

    @Test func accountSwitchRejectsLateRowsAndWaitsFromThePreviousAccount() async throws {
        let cache = TelegramCache()
        let id = UUID()
        let first = try #require(cache.browseSession(id, account: "101"))
        let second = try #require(cache.browseSession(id, account: "202"))
        let old = cache.directory(first)
        _ = try await old.page(main, retry: false) { self.known }
        let (page, rows) = try await pending { load in
            try await old.page(.init(scope: .main, refresh: true), retry: false, load: load)
        }
        let (metadata, folders) = try await pending { load in
            try await old.folders(refresh: true, retry: false, load: load)
        }
        let current = cache.directory(second)
        rows.resume(returning: known)
        folders.resume(throwing: TelegramError.floodWait(seconds: 30))
        await #expect(throws: CancellationError.self) { _ = try await page.value }
        await #expect(throws: CancellationError.self) { _ = try await metadata.value }
        await #expect(throws: CancellationError.self) { _ = try await old.page(main, retry: true, load: unexpectedLoad) }
        #expect(current !== old)
        #expect(old.snapshots.isEmpty)
        #expect(old.wait == nil)
        #expect(current.snapshots.isEmpty)
        #expect(current.wait == nil)
        _ = try await current.page(main, retry: false) { .init(items: [], next: nil, total: 0) }
        #expect(current.snapshots[.main]?.total == 0)
    }
}
