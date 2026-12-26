import AVFoundation
import Combine
import Foundation
import os
import Testing
@testable import Wharf
@testable import WharfTelegram

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct FilePlaylistTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let requests = OSAllocatedUnfairLock(initialState: 0)

    private func observedViewer(in model: AppModel) -> ViewerCenter {
        let reject: @Sendable () -> CancellationError = { [requests] in
            requests.withLock { $0 += 1 }
            return CancellationError()
        }
        model.transferStart = { _ in throw reject() }
        let player = PlaybackController(model: model, telegramCoverFetch: { _, _, _, _, _ in throw reject() },
                                        telegramOpen: { _, _, _, _ in throw reject() })
        let viewer = ViewerCenter(model: model, playback: player) { _ in throw reject() }
        model.musicViewer = viewer
        return viewer
    }

    private func listing(_ path: String, in model: AppModel) throws -> FileRef {
        let version = try #require(DownloadDestination.version(at: model.localRoot.appending(path: path)))
        let stamp = Date(timeIntervalSince1970: Double(version.modifiedSeconds)).ISO8601Format()
        let row = EngineItem(name: (path as NSString).lastPathComponent, path: path, isDir: false,
                             size: version.size, hasSize: true, modTime: stamp)
        return FileRef(row, location: .local, directory: path.split(separator: "/").dropLast().joined(separator: "/"))
    }

    // Untagged, one second of mono PCM. Close the writer before reading the listing's size and date.
    private func tone(_ path: String, frequency: Double, in model: AppModel) throws -> FileRef {
        let url = model.localRoot.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let rate = 22_050.0
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
            ])
            defer { file.close() }
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate)))
            buffer.frameLength = buffer.frameCapacity
            let channels = try #require(buffer.floatChannelData)
            for frame in 0..<Int(buffer.frameLength) {
                channels[0][frame] = Float(0.1 * sin(2 * .pi * frequency * Double(frame) / rate))
            }
            try file.write(from: buffer)
        }
        return try listing(path, in: model)
    }

    @Test func unopenedSameNamedSongsPersistOnceWithoutCopyingOrChangingPlayback() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = observedViewer(in: model)
        let player = viewer.playback
        defer { player.close() }
        let standby = try tone("Standby.wav", frequency: 110, in: model)
        let first = try tone("East/Signal.wav", frequency: 220, in: model)
        let second = try tone("West/Signal.wav", frequency: 330, in: model)
        let paths = try FileManager.default.subpathsOfDirectory(atPath: model.localRoot.path).sorted()
        player.player.isMuted = true
        try #require(player.start([standby], at: 0))
        player.pause()
        let item = player.itemID
        let queueChanges = player.$queue.dropFirst().sink { _ in Issue.record("Unexpected queue edit") }
        let transfers = model.$transfers.dropFirst().sink { _ in Issue.record("Unexpected transfer edit") }
        defer { queueChanges.cancel(); transfers.cancel() }
        let store = model.localPlaylists
        await store.waitForPersistence()
        #expect(store.playlists.isEmpty && !store.canAdd(first))
        let a = try #require(await FilePlaylistSource.verified(first, in: model))
        let b = try #require(await FilePlaylistSource.verified(second, in: model))
        #expect(a.canStartPlaylistDraft(in: model) && b.canStartPlaylistDraft(in: model))
        #expect(a.title == "Signal" && b.title == a.title && a.duration == 1)
        #expect(!a.hasSameSource(as: b))
        let id = try await store.create(name: "Signals", adding: a)
        try await store.add(b, to: id)
        let relisted = try listing(first.path, in: model)
        let duplicate = try #require(await FilePlaylistSource.verified(relisted, in: model))
        #expect(relisted.id != first.id && duplicate.hasSameSource(as: a))
        await #expect(throws: LocalPlaylistError.duplicateTrack) { try await store.add(duplicate, to: id) }
        await store.waitForPersistence()

        let restored = AppModel(isolatedRoot: root)
        await restored.localPlaylists.waitForPersistence()
        let saved = try #require(restored.localPlaylists.playlists.first)
        #expect(saved.id == id && saved.tracks.count == 2)
        let plan = try await restored.localPlaylists.selection(saved, startingAt: saved.tracks.last?.id)
        #expect(plan.index == 1)
        #expect(plan.entries.map(\.file.path) == [first.path, second.path])
        #expect(player.queue == [standby] && player.itemID == item && player.index == 0)
        #expect(player.player.rate == 0 && viewer.surface == nil)
        #expect(model.transfers.isEmpty && restored.transfers.isEmpty && model.offlineCacheJob == nil)
        #expect(requests.withLock { $0 } == 0)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: model.localRoot.path).sorted() == paths)
        await model.mediaHistory.waitForPersistence()
        #expect(model.mediaHistory.entries.isEmpty)
    }

    @Test func sameSizeReplacementExpiresTheShortcutAndBothSavePaths() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let store = model.localPlaylists
        let id = try await store.create(name: "Pending")
        let file = try tone("Signal.wav", frequency: 220, in: model)
        let draft = try #require(await FilePlaylistSource.verified(file, in: model))
        try #require(draft.canStartPlaylistDraft(in: model))
        let pending = try #require(FilePlaylistSource.Selection(file, in: model))
        let verified = await pending.verify(in: model)
        #expect(verified?.hasSameSource(as: draft) == true)
        let replacement = try tone("Other.wav", frequency: 440, in: model)
        let url = model.localRoot.appending(path: file.path)
        let stamp = try #require(file.modTime)
        let date = try Date(stamp, strategy: .iso8601)
        try Data(contentsOf: model.localRoot.appending(path: replacement.path)).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let relisted = try listing(file.path, in: model)
        try #require(relisted.matchesMusicItem(file)) // Even the listing timestamp is unchanged.
        #expect(draft.localIssue(root: model.localRoot) == .changed)
        #expect(!draft.canStartPlaylistDraft(in: model))
        #expect(await pending.verify(in: model) == nil)
        await #expect(throws: LocalPlaylistError.unavailable) { try await store.create(name: "New", adding: draft) }
        await #expect(throws: LocalPlaylistError.unavailable) { try await store.add(draft, to: id) }
        #expect(store.playlists.map(\.id) == [id] && store.playlists.first?.tracks.isEmpty == true)
        let current = try #require(await FilePlaylistSource.verified(relisted, in: model))
        #expect(!current.hasSameSource(as: draft))
    }

    @Test func nonMusicCorruptAudioAndCopyOnlyOrUnsafeSourcesAreIneligible() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = observedViewer(in: model)
        defer { viewer.playback.close() }
        let local = try tone("Signal.wav", frequency: 220, in: model)
        let url = model.localRoot.appending(path: local.path)
        try FileManager.default.copyItem(at: url, to: model.localRoot.appending(path: "Notes.txt"))
        try Data("Not an audio stream".utf8).write(to: model.localRoot.appending(path: "Broken.flac"))
        try FileManager.default.createDirectory(at: model.localRoot.appending(path: "Folder.wav"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: model.localRoot.appending(path: "Link.wav"), withDestinationURL: url)
        let broken = try listing("Broken.flac", in: model)
        let version = try #require(HistoryFile.version(broken, root: model.localRoot))
        try #require(model.localPlaylists.canAdd(broken, version: version)) // Metadata alone would admit it.
        let external = UUID(), email = UUID()
        model.connections = [connection(external, service: .sftp), connection(email, service: .email)]
        func source(_ location: LocationRef, name: String = "Signal.wav", handle: String? = nil) -> FileRef {
            FileRef(location: location, directory: "", name: name, size: local.size, handle: handle, modTime: local.modTime)
        }
        let blocked = [try listing("Notes.txt", in: model), broken, source(.local, name: "Folder.wav"),
                       source(.local, name: "Link.wav"), source(.local, handle: "other"), source(.folder(UUID())),
                       source(.shareInbox), source(.connection(external)), source(.connection(email), handle: "attachment")]
        for file in blocked {
            #expect(await FilePlaylistSource.verified(file, in: model) == nil)
        }
        #expect(await FilePlaylistSource.verified(local, in: model) != nil)
        #expect(model.transfers.isEmpty && viewer.playback.queue.isEmpty && requests.withLock { $0 } == 0)
        await model.localPlaylists.waitForPersistence()
        #expect(model.localPlaylists.playlists.isEmpty)
    }

    private func connection(_ id: UUID, service: Service) -> Connection {
        Connection(id: id, name: "Fixture", service: service, address: "", port: nil, user: "42", share: "",
                   startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")
    }

    @Test func telegramRequiresCurrentUnprotectedListingAndNeverFetchesMedia() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = observedViewer(in: model)
        defer { viewer.playback.close() }
        let id = UUID(), location = LocationRef.connection(id)
        model.connections = [connection(id, service: .telegram)]
        let login = try #require(model.telegramBrowseSession(location))
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 17))
        let directory = try TelegramRoute.folder(folder).component()
        let chatKey = TelegramCache.key(id, TelegramCache.peerKey(folder.peer))
        model.telegramCache.chats[chatKey] = TelegramChat(peer: folder.peer, kind: .group, title: "Fixture", isArchived: false,
                                                         isForum: false, isProtected: false, canSendMedia: true)
        func row(_ session: TelegramBrowseSession, revision: String = "first", protected: Bool = false) throws
            -> (file: FileRef, token: TelegramAudioRendition) {
            let owner = try #require(session.ownerID)
            let token = TelegramAudioRendition(accountID: owner, generation: session.generation, revision: revision, canExport: !protected)
            var audio = TelegramAudioMetadata(title: "Signal", revisionKey: revision)
            audio.rendition = token
            let media = TelegramMediaID(folder: folder, messageID: 9, attachment: "document:11")
            let item = TelegramMediaItem(id: media, kind: .audio, fileName: "Signal.flac", size: 456, mimeType: "audio/flac",
                                         date: Date(timeIntervalSince1970: 0), hasThumbnail: false, isProtected: protected, audio: audio)
            let projected = try TelegramEngineAdapter.engineItem(item, root: directory, session: session)
            return (FileRef(projected, location: location, directory: directory), token)
        }
        let (file, token) = try row(login)
        let store = model.localPlaylists
        #expect(await FilePlaylistSource.verified(file, in: model) == nil) // Local AV probing must not handle Telegram.
        let track = try #require(store.track(for: file))
        try #require(track.isTelegram && track.canStartPlaylistDraft(in: model))
        let playlist = try await store.create(name: "Signals", adding: track)
        #expect(store.playlists.first?.tracks.first?.hasSameSource(as: track) == true)
        let other = TelegramBrowseSession(connection: id, account: "43", generation: login.generation)
        let foreign = try row(other).file
        let protected = try row(login, protected: true).file
        #expect(store.track(for: foreign) == nil && store.track(for: protected) == nil)
        model.telegramCache.chats[chatKey]?.isProtected = true
        #expect(store.track(for: file) == nil && !track.canStartPlaylistDraft(in: model))
        await #expect(throws: LocalPlaylistError.unavailable) { try await store.add(track, to: playlist) }
        model.telegramCache.chats[chatKey]?.isProtected = false
        try #require(track.canStartPlaylistDraft(in: model))
        token.invalidate(notify: false)
        #expect(store.track(for: file) == nil && !track.canStartPlaylistDraft(in: model))
        await #expect(throws: LocalPlaylistError.unavailable) { try await store.add(track, to: playlist) }
        let edited = try row(login, revision: "edited").file
        let revised = try #require(store.track(for: edited))
        #expect(!revised.hasSameSource(as: track))
        model.telegramCache.invalidateBrowseSession(id)
        #expect(store.track(for: edited) == nil && !revised.canStartPlaylistDraft(in: model))
        await #expect(throws: LocalPlaylistError.unavailable) { try await store.add(revised, to: playlist) }
        #expect(store.playlists.first?.tracks.count == 1)
        #expect(viewer.playback.queue.isEmpty && viewer.surface == nil)
        #expect(requests.withLock { $0 } == 0 && model.transfers.isEmpty && model.offlineCacheJob == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)
    }
}
