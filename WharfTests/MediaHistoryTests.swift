import AVFoundation
import Foundation
import Testing
@testable import Wharf

@MainActor
struct MediaHistoryTests {
    private struct Files {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        @MainActor var model: AppModel { AppModel(isolatedRoot: root) }
        var local: URL { root.appending(path: "Files", directoryHint: .isDirectory) }

        func make(_ name: String = "Film.mp4", directory: String = "", byte: UInt8 = 1) throws -> FileRef {
            let folder = local.appending(path: directory, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: byte, count: 256).write(to: folder.appending(path: name), options: .atomic)
            return FileRef(location: .local, directory: directory, name: name, size: 256)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult
    private func load(_ file: FileRef, in files: Files, store: MediaHistoryStore, duration: Double? = 100,
                      seekable: Bool = true, unprotected: Bool = true) throws -> UUID {
        let id = UUID()
        let version = try #require(HistoryFile.version(file, root: files.local))
        store.begin(file, id: id)
        store.loaded(id: id, version: version, unprotected: unprotected, title: "Track", artist: "Artist",
                     duration: duration, seekable: seekable)
        return id
    }

    @Test func onlyActualPlayingInTheCurrentSessionCanCreateOrAdvanceHistory() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let store = files.model.mediaHistory
        let movie = try files.make()
        let first = try load(movie, in: files, store: store)
        store.sample(id: first, status: .waitingToPlayAtSpecifiedRate, elapsed: 12, checkpoint: true)
        store.sample(id: first, status: .paused, elapsed: 12, checkpoint: true)
        store.end(first)
        let skipped = try load(movie, in: files, store: store)
        let denied = try load(movie, in: files, store: store, unprotected: false)
        store.sample(id: denied, status: .playing, elapsed: 13)
        let current = try load(movie, in: files, store: store)
        store.sample(id: skipped, status: .playing, elapsed: 14)
        store.sample(id: current, status: .playing, elapsed: .nan)
        #expect(store.entries.isEmpty)
        let now = ContinuousClock.now
        store.sample(id: current, status: .playing, elapsed: 9.99, now: now)
        #expect(store.entries.count == 1)
        #expect(store.entries.first?.resumeAt == nil)
        store.sample(id: current, status: .playing, elapsed: 18, now: now + .seconds(8))
        #expect(store.entries.first?.elapsed == 9.99)
        store.sample(id: current, status: .playing, elapsed: 25, now: now + .seconds(15))
        #expect(store.entries.first?.resumeAt == 25)
        store.sample(id: skipped, status: .paused, elapsed: 90, checkpoint: true)
        store.end(first)
        #expect(store.entries.first?.resumeAt == 25)
        store.sample(id: current, status: .paused, elapsed: 10, checkpoint: true)
        #expect(store.entries.first?.resumeAt == 10)
        store.sample(id: current, status: .paused, elapsed: 94.99, checkpoint: true)
        #expect(store.entries.first?.resumeAt == 94.99)
        store.sample(id: current, status: .paused, elapsed: 95, checkpoint: true)
        #expect(store.entries.first?.resumeAt == nil)
        store.sample(id: current, status: .paused, elapsed: 40, ended: true)
        store.sample(id: current, status: .paused, elapsed: 40, checkpoint: true)
        #expect(store.entries.first?.elapsed == 100)
        #expect(store.entries.first?.resumeAt == nil)
        await store.waitForPersistence()
    }

    @Test func unknownDurationsShortClipsNonseekableItemsAndAudioNeverResume() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let store = files.model.mediaHistory
        let movie = try files.make(), audio = try files.make("Song.m4a")
        let cases: [(FileRef, Double?, Bool)] = [(movie, nil, true), (movie, 100, false), (movie, 8, true), (audio, 100, true)]
        for (file, length, seekable) in cases {
            let id = try load(file, in: files, store: store, duration: length, seekable: seekable)
            store.sample(id: id, status: .playing, elapsed: 15)
            #expect(store.entries.first?.resumeAt == nil)
        }
        #expect(store.entries.map(\.kind) == [.music, .videos])
        #expect(store.entries.first?.title == "Track")
        #expect(store.entries.first?.artist == "Artist")
        await store.waitForPersistence()
    }

    @Test func exactPathsDeduplicateAndBoundEachKindAcrossRelaunch() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let store = files.model.mediaHistory
        let song = try files.make("A.mp3")
        let songID = try load(song, in: files, store: store)
        store.sample(id: songID, status: .playing, elapsed: 1)
        for number in 0...20 {
            let file = try files.make(directory: "Folder \(number)")
            let id = try load(file, in: files, store: store)
            store.sample(id: id, status: .playing, elapsed: 11)
        }
        let replay = try #require(store.entries.first { $0.file.directory == "Folder 4" })
        let replayID = try load(replay.file, in: files, store: store)
        store.sample(id: replayID, status: .playing, elapsed: 20)
        #expect(store.entries.first?.id == replay.id)
        #expect(store.entries.filter { $0.kind == .videos }.count == 20)
        #expect(!store.entries.contains { $0.file.directory == "Folder 0" })
        #expect(store.entries.last?.file.name == song.name)
        await store.waitForPersistence()
        let folder = files.root.appending(path: "Support/MediaHistory", directoryHint: .isDirectory)
        let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        let restored = files.model.mediaHistory
        await restored.waitForPersistence()
        #expect(restored.entries == store.entries)
        let selection = try await restored.selection([replay], at: 0)
        #expect(selection.entries.first?.resumeAt == 20) // not the stale snapshot's 11
    }

    @Test func removeAndClearFencePlayingLoadingAndLateUpdatesWithoutDeletingFiles() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let store = files.model.mediaHistory
        let movie = try files.make()
        let song = try files.make("Song.flac")
        let first = try load(movie, in: files, store: store)
        store.sample(id: first, status: .playing, elapsed: 12)
        let row = try #require(store.entries.first)
        store.remove(row.id)
        store.sample(id: first, status: .playing, elapsed: 20, checkpoint: true)
        store.sample(id: first, status: .paused, elapsed: 23, checkpoint: true)
        #expect(store.entries.isEmpty)
        let replay = try load(movie, in: files, store: store)
        store.sample(id: replay, status: .playing, elapsed: 15)
        let second = try load(song, in: files, store: store)
        store.sample(id: second, status: .playing, elapsed: 2)
        store.clear(.music)
        store.sample(id: second, status: .playing, elapsed: 30, now: .now + .seconds(60))
        #expect(store.entries.map(\.kind) == [.videos])
        let pending = UUID()
        store.begin(movie, id: pending)
        store.clear(.videos)
        let version = try #require(HistoryFile.version(movie, root: files.local))
        store.loaded(id: pending, version: version, unprotected: true, title: "", artist: nil, duration: 100, seekable: true)
        store.sample(id: pending, status: .playing, elapsed: 25)
        #expect(store.entries.isEmpty)
        await store.waitForPersistence()
        let restored = files.model.mediaHistory
        await restored.waitForPersistence()
        #expect(restored.entries.isEmpty)
        #expect(HistoryFile.version(song, root: files.local) != nil)
        #expect(HistoryFile.version(movie, root: files.local) == version)
    }

    @Test func rejectSymlinksNonlocalHandlesAndTraversal() throws {
        let files = Files()
        defer { files.cleanUp() }
        let movie = try files.make(directory: "Series")
        let manager = FileManager.default
        try manager.createSymbolicLink(at: files.local.appending(path: "Link"), withDestinationURL: files.local.appending(path: "Series"))
        try manager.createSymbolicLink(at: files.local.appending(path: movie.name), withDestinationURL: files.local.appending(path: movie.path))
        for directory in ["", "Link", "../Files/Series", "./Series", "/Series", "Series/"] {
            let file = FileRef(location: .local, directory: directory, name: movie.name, size: nil)
            #expect(HistoryFile.version(file, root: files.local) == nil)
        }
        for location in [LocationRef.folder(UUID()), .connection(UUID()), .shareInbox] {
            let file = FileRef(location: location, directory: movie.directory, name: movie.name, size: nil)
            #expect(HistoryFile.version(file, root: files.local) == nil)
        }
        let opaque = FileRef(location: .local, directory: movie.directory, name: movie.name, size: nil, handle: "opaque")
        #expect(HistoryFile.version(opaque, root: files.local) == nil)
        let hidden = try files.make(".temporary.mp4"), list = try files.make("list.m3u8")
        #expect(HistoryFile.kind(hidden) == nil)
        #expect(HistoryFile.kind(list) == nil)
    }

    @Test func replacementBetweenOpenAndFirstPlayNeverAttachesAnOldPosition() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let store = files.model.mediaHistory
        let original = try files.make()
        let first = try load(original, in: files, store: store)
        let replacement = try files.make(byte: 2)
        store.sample(id: first, status: .playing, elapsed: 30)
        #expect(store.entries.isEmpty)
        let next = try load(replacement, in: files, store: store)
        store.sample(id: next, status: .playing, elapsed: 1)
        #expect(store.entries.first?.resumeAt == nil)
        try FileManager.default.removeItem(at: files.local.appending(path: replacement.path))
        store.sample(id: next, status: .paused, elapsed: 35, checkpoint: true)
        #expect(store.entries.isEmpty)
        await store.waitForPersistence()
    }

    @Test func sameSizeReplacementWithRestoredMtimeIsDismissedWithoutChangingThePlayer() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let model = files.model
        let store = model.mediaHistory
        let movie = try files.make()
        let url = files.local.appending(path: movie.name)
        let preserved = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: preserved], ofItemAtPath: url.path)
        let id = try load(movie, in: files, store: store)
        store.sample(id: id, status: .playing, elapsed: 20)
        let original = try #require(store.entries.first)
        _ = try files.make(byte: 7)
        try FileManager.default.setAttributes([.modificationDate: preserved], ofItemAtPath: url.path)
        let playback = PlaybackController(model: model)
        let viewer = ViewerCenter(model: model, playback: playback)
        let previous = playback.itemID
        await #expect(throws: MediaHistoryError.changed) { try await viewer.openHistory([original], at: 0) }
        #expect(viewer.surface == nil)
        #expect(playback.phase == .idle)
        #expect(playback.itemID == previous)
        #expect(store.entries.isEmpty)
        let new = try load(movie, in: files, store: store)
        store.sample(id: new, status: .playing, elapsed: 3)
        #expect(store.entries.first?.id != original.id)
        await #expect(throws: MediaHistoryError.unavailable) { try await viewer.openHistory([original], at: 0) }
        await store.waitForPersistence()
    }

    @Test func inPlaceOverwriteWithRestoredMtimeIsNotTheSameVersionAfterRelaunch() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let store = files.model.mediaHistory
        let movie = try files.make()
        let url = files.local.appending(path: movie.name)
        let preserved = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: preserved], ofItemAtPath: url.path)
        let id = try load(movie, in: files, store: store)
        store.sample(id: id, status: .playing, elapsed: 20)
        await store.waitForPersistence()
        let original = try #require(store.entries.first?.version)
        let writer = try FileHandle(forWritingTo: url)
        try writer.write(contentsOf: Data(repeating: 2, count: 256))
        try writer.close()
        try FileManager.default.setAttributes([.modificationDate: preserved], ofItemAtPath: url.path)
        let changed = try #require(HistoryFile.version(movie, root: files.local))
        #expect(changed.identity.inode == original.identity.inode)
        #expect(changed != original)
        let restored = files.model.mediaHistory
        await restored.waitForPersistence()
        #expect(restored.entries.isEmpty)
    }

    @Test func musicSelectionKeepsOrderAndSkipsMissingSiblings() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let store = files.model.mediaHistory
        var chosen: [MediaHistoryEntry] = []
        for name in ["1.m4a", "2.m4a", "3.m4a"] {
            let song = try files.make(name)
            let id = try load(song, in: files, store: store)
            store.sample(id: id, status: .playing, elapsed: 4)
            chosen.append(try #require(store.entries.first))
        }
        try FileManager.default.removeItem(at: files.local.appending(path: "1.m4a"))
        let result = try await store.selection(chosen, at: 2)
        #expect(result.entries.map(\.file.name) == ["2.m4a", "3.m4a"])
        #expect(result.index == 1)
        await store.waitForPersistence()
    }

    #if DEBUG
    @Test func sharedPlayerRecordsAdvancingAudioButDoesNotAutoStartTheNextVideo() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let model = files.model
        let store = model.mediaHistory
        let song = FileRef(location: .local, directory: "", name: "Track.m4a", size: nil)
        let movie = try files.make()
        try await DebugMediaFixtures.writeAudio(to: files.local.appending(path: song.name), seconds: 8, frequency: 440, tags: [])
        let playback = PlaybackController(model: model)
        defer { playback.close() }
        playback.player.isMuted = true
        playback.start([song, movie], at: 0)
        #expect(store.entries.isEmpty)
        let deadline = ContinuousClock.now + .seconds(8)
        while store.entries.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(store.entries.first?.file.name == song.name)
        let item = try #require(playback.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        #expect(playback.current == song)
        #expect(playback.hasNext)
        playback.next()
        #expect(playback.current == movie)
        playback.close() // skip the pending movie before it becomes playable
        #expect(store.entries.map(\.kind) == [.music])
        await store.waitForPersistence()
    }

    @Test func realVideoSeekAndStartOverReuseThePlayerWithoutAutoPlayingInBackground() async throws {
        let files = Files()
        defer { files.cleanUp() }
        let model = files.model
        let store = model.mediaHistory
        await DebugMediaFixtures.make(in: model.localRoot)
        let movie = FileRef(location: .local, directory: "", name: "Harbour Walk.mp4", size: nil)
        let id = try load(movie, in: files, store: store, duration: 12)
        store.sample(id: id, status: .playing, elapsed: 10.25)
        await store.waitForPersistence()
        let relaunched = files.model
        await relaunched.mediaHistory.waitForPersistence()
        let row = try #require(relaunched.mediaHistory.entries.first)
        let playback = PlaybackController(model: relaunched)
        defer { playback.close() }
        playback.updateScenePhase(.background)
        let viewer = ViewerCenter(model: relaunched, playback: playback)
        for startOver in [false, true] {
            try await viewer.openHistory([row], at: 0, startOver: startOver)
            let deadline = ContinuousClock.now + .seconds(8)
            while playback.phase == .loading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try #require(playback.phase == .ready)
            #expect(playback.player.timeControlStatus == .paused)
            #expect(playback.session == nil)
            #expect(playback.queue.count == 1)
            #expect(viewer.surface == .video)
            let expected = startOver ? 0.0 : 10.25
            #expect(abs(playback.player.currentTime().seconds - expected) < 0.25)
            #expect(relaunched.mediaHistory.entries.first == row) // a paused seek is not a play
        }
    }
    #endif
}
