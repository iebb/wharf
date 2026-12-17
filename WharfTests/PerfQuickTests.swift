import Combine
import Foundation
import Testing
@testable import Wharf

/// Quick performance fixes (5540): the transfer poll, the folder's cached and
/// chunked rows, and Save to Wharf listing items as they copy.
@MainActor
struct PerfQuickTests {
    @MainActor
    final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PerfQuick-\(UUID().uuidString)", isDirectory: true)
    }

    private func historyFile(_ root: URL) -> URL {
        root.appendingPathComponent("Support/transfers.json")
    }

    private func savedHistory(_ root: URL) throws -> [TransferJob] {
        try JSONDecoder().decode([TransferJob].self, from: Data(contentsOf: historyFile(root)))
    }

    private func job(_ id: String, state: String = "waiting", sampledAgo: TimeInterval? = nil) -> TransferJob {
        var job = TransferJob(id: id, action: "copy", name: "\(id).txt", source: .local, sourcePath: "\(id).txt",
                              sourceLabel: "On My iPhone", destination: .local, destinationDirectory: "Copies",
                              destinationName: "\(id).txt", destinationLabel: "On My iPhone", state: state, bytes: 0,
                              total: nil, message: "", code: "", sourcePresent: nil, destinationExists: nil, newNames: [],
                              replace: false)
        // No speed sample unless a test asks for one.
        job.sampleDate = sampledAgo.map { Date(timeIntervalSinceNow: -$0) } ?? .distantFuture
        return job
    }

    private func status(_ state: String, bytes: Int64 = 0) -> EngineData {
        EngineData(state: state, bytes: bytes, total: 100, hasTotal: true, resumes: false, backgroundCompletion: false)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: Transfer poll

    @Test func pollStopsWhenIdleAndRestartsWhenAJobStarts() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let statuses = Box<[String: EngineData]>([:])
        model.transferStatus = { statuses.value[$0] }
        model.transferPollInterval = .milliseconds(10)

        statuses.value["a"] = status("copying", bytes: 10)
        model.transfers = [job("a")]
        // Nothing polls until the app's window asks for it.
        #expect(!model.isPollingTransfers)
        model.startTransferPolling()
        #expect(model.isPollingTransfers)
        #expect(await waitUntil { model.transfers.first?.state == "copying" })
        #expect(model.isPollingTransfers)
        statuses.value["a"] = status("completed", bytes: 100)
        #expect(await waitUntil { !model.isPollingTransfers })
        #expect(model.transfers.first?.state == "completed")
        #expect(try savedHistory(root).first?.state == "completed")

        // Unchanged history and finished jobs leave it stopped.
        model.transfers = model.transfers
        #expect(!model.isPollingTransfers)

        // Start, retry, Save to Wharf and Telegram sends all add a job: polling resumes.
        statuses.value["b"] = status("waiting")
        model.transfers.insert(job("b"), at: 0)
        #expect(model.isPollingTransfers)
        statuses.value["b"] = status("completed", bytes: 100)
        #expect(await waitUntil { !model.isPollingTransfers })
        #expect(model.transfers.map(\.state) == ["completed", "completed"])

        model.stopTransferPolling()
        model.transfers.insert(job("c"), at: 0)
        #expect(!model.isPollingTransfers)
    }

    @Test func launchRecoveryIsSavedByTheFirstPollThenThePollStops() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Support"), withIntermediateDirectories: true)
        try JSONEncoder().encode([job("a", state: "copying"), job("b", state: "completed")]).write(to: historyFile(root))

        let model = AppModel(isolatedRoot: root)
        model.transferStatus = { _ in Issue.record("No job should be polled"); return nil }
        #expect(model.transfers.map(\.state) == ["failed", "completed"])
        #expect(model.transfers.first?.code == "interrupted")
        // load() itself doesn't write; the first poll does, as before.
        #expect(try savedHistory(root).map(\.state) == ["copying", "completed"])

        model.startTransferPolling()
        #expect(await waitUntil { !model.isPollingTransfers })
        let saved = try savedHistory(root)
        #expect(saved.map(\.state) == ["failed", "completed"])
        #expect(saved.first?.code == "interrupted")
    }

    @Test func refreshWritesOnlyWhenTheHistoryChangesAndPublishesOncePerJob() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let statuses = Box<[String: EngineData]>([:])
        model.transferStatus = { statuses.value[$0] }
        var waiting = job("a")
        waiting.total = 100
        model.transfers = [waiting]
        model.saveTransfers()
        let publishes = Box(0)
        let observation = model.objectWillChange.sink { _ in publishes.value += 1 }
        defer { observation.cancel() }

        // The engine reports nothing new: no publish, no write.
        statuses.value["a"] = status("waiting")
        try FileManager.default.removeItem(at: historyFile(root))
        await model.refreshTransfers()
        #expect(!FileManager.default.fileExists(atPath: historyFile(root).path))
        #expect(publishes.value == 0)

        // State and progress change: one publish for the job, one write.
        statuses.value["a"] = status("copying", bytes: 40)
        await model.refreshTransfers()
        #expect(publishes.value == 1)
        #expect(try savedHistory(root).first?.state == "copying")
        #expect(try savedHistory(root).first?.bytes == 40)

        // Same again: nothing.
        try FileManager.default.removeItem(at: historyFile(root))
        await model.refreshTransfers()
        #expect(!FileManager.default.fileExists(atPath: historyFile(root).path))
        #expect(publishes.value == 1)

        // Progress alone is saved.
        statuses.value["a"] = status("copying", bytes: 70)
        await model.refreshTransfers()
        #expect(try savedHistory(root).first?.bytes == 70)

        // Every state change is saved, so load() can recover it.
        statuses.value["a"] = status("failed", bytes: 70)
        try FileManager.default.removeItem(at: historyFile(root))
        await model.refreshTransfers()
        #expect(try savedHistory(root).first?.state == "failed")
    }

    @Test func aSpeedSampleAloneIsPublishedButNotWritten() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        model.transferStatus = { _ in EngineData(state: "copying", bytes: 0, resumes: false, backgroundCompletion: false) }
        model.transfers = [job("a", state: "copying", sampledAgo: 5)]
        model.saveTransfers()
        try FileManager.default.removeItem(at: historyFile(root))
        await model.refreshTransfers()
        #expect(model.transfers.first?.speed == 0)
        #expect(!FileManager.default.fileExists(atPath: historyFile(root).path))
        #expect(!model.transfersNeedSaving)
    }

    // MARK: Folder rows

    private func items(_ names: [String]) -> [EngineItem] {
        names.map { EngineItem(name: $0, path: $0, isDir: false, size: 1, hasSize: true, modTime: nil, count: nil) }
    }

    @Test func gridChunksKeepOrderAndCount() {
        let all = items((1...10).map { "File \($0).txt" })
        let rows = FolderGrid.rows(all, columns: 3)
        #expect(rows.map(\.items.count) == [3, 3, 3, 1])
        #expect(rows.flatMap(\.items) == all)
        #expect(rows.map(\.isFirst) == [true, false, false, false])
        #expect(rows.map(\.isLast) == [false, false, false, true])
        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(FolderGrid.rows([], columns: 3).isEmpty)
        #expect(FolderGrid.rows(all, columns: 0).count == all.count)
        let single = FolderGrid.rows(Array(all.prefix(2)), columns: 4)
        #expect(single.count == 1 && single[0].isFirst && single[0].isLast)
    }

    @Test func gridLineIdentityIsItsSectionAndEveryTile() {
        let all = items((1...10).map { "File \($0).txt" })
        // The same tiles give the same line; a line keeps its first tile but
        // not its identity when another tile changes, or in another section.
        #expect(FolderGrid.rows(all, columns: 3).map(\.id) == FolderGrid.rows(all, columns: 3).map(\.id))
        let shorter = FolderGrid.rows(Array(all.prefix(8)), columns: 3)
        let full = FolderGrid.rows(all, columns: 3)
        #expect(shorter[0].id == full[0].id)
        #expect(shorter[2].items.first == full[2].items.first && shorter[2].id != full[2].id)
        let november = FolderGrid.chunks(all, columns: 3, section: "2026-11")
        let october = FolderGrid.chunks(all, columns: 3, section: "2026-10")
        #expect(Set(november.map(\.id)).isDisjoint(with: october.map(\.id)))
    }

    @Test func gridColumnsMatchTheAdaptiveGrid() {
        // GridItem(.adaptive(minimum: 104), spacing: 16)
        #expect(FolderGrid.columns(width: 0) == 1)
        #expect(FolderGrid.columns(width: 104) == 1)
        #expect(FolderGrid.columns(width: 223) == 1)
        #expect(FolderGrid.columns(width: 224) == 2)
        #expect(FolderGrid.columns(width: 362) == 3)   // 402 pt iPhone minus 40 pt insets
        #expect(FolderGrid.columns(width: 784) == 6)
    }

    @Test func visibleRowsAreWorkedOutOncePerChange() {
        let cache = FolderVisibleCache()
        let route = FolderRoute(location: .local, path: "")
        let listing = items(["b.txt", "A.txt", "c.jpg"])
        let first = cache.rows(route: route, items: listing, lyricsLinks: nil, query: "", key: .name, direction: .ascending)
        #expect(first.map(\.name) == ["A.txt", "b.txt", "c.jpg"])
        _ = cache.rows(route: route, items: listing, lyricsLinks: nil, query: "", key: .name, direction: .ascending)
        #expect(cache.computations == 1)
        let searched = cache.rows(route: route, items: listing, lyricsLinks: nil, query: "TXT", key: .name, direction: .ascending)
        #expect(searched.map(\.name) == ["A.txt", "b.txt"])
        #expect(cache.computations == 2)
        let reversed = cache.rows(route: route, items: listing, lyricsLinks: nil, query: "TXT", key: .name, direction: .descending)
        #expect(reversed.map(\.name) == ["b.txt", "A.txt"])
        #expect(cache.computations == 3)
        _ = cache.rows(route: route, items: listing + items(["d.txt"]), lyricsLinks: nil, query: "TXT", key: .name, direction: .descending)
        #expect(cache.computations == 4)
        _ = cache.rows(route: FolderRoute(location: .local, path: "Other"), items: listing + items(["d.txt"]), lyricsLinks: nil,
                       query: "TXT", key: .name, direction: .descending)
        #expect(cache.computations == 5)
    }

    // MARK: Save to Wharf

    @Test func shareSheetListsItemsAsTheyCopyAndSaveWaitsForAll() throws {
        let model = ShareSheetModel(backend: SampleShareBackend(scenario: "ready")) { _ in }
        #expect(model.loading)
        #expect(!model.primaryEnabled)
        let made = SampleShareBackend.makeItems()
        try #require(made.count >= 2)
        model.showLoaded(Array(made.prefix(1)))
        #expect(model.items == Array(made.prefix(1)))
        #expect(model.loading)
        #expect(!model.primaryEnabled)
        model.showLoaded(made)
        #expect(model.items == made)
        #expect(!model.primaryEnabled)
        model.setItems(made)
        #expect(!model.loading)
        #expect(model.primaryEnabled)
        #expect(model.session.pending == made.map(\.id))
        // A late partial list can't replace the full one.
        model.showLoaded(Array(made.prefix(1)))
        #expect(model.items == made)
    }

    @Test func loaderReportsEachCopiedItem() async throws {
        let folder = makeRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var providers: [NSItemProvider] = []
        for name in ["One.txt", "Two.txt", "Three.txt"] {
            let file = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            providers.append(try #require(NSItemProvider(contentsOf: file)))
        }
        let reported = Box<[[String]]>([])
        // Handed to the loader once, as the extension does.
        nonisolated(unsafe) let handed = providers
        let items = await ShareItemLoader.load(handed) { reported.value.append($0.map(\.name)) }
        #expect(items.count == 3)
        #expect(reported.value.map(\.count) == [1, 2, 3])
        #expect(reported.value.last == items.map(\.name))
        if let copied = items.first?.file {
            try? FileManager.default.removeItem(at: copied.deletingLastPathComponent().deletingLastPathComponent())
        }
    }
}
