import AVFoundation
import CryptoKit
import MediaPlayer
import UIKit
import Foundation
import Testing
import WharfTelegram
@testable import Wharf

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct TelegramMusicOwnerTests {
    private let id = UUID()
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let peer = TelegramPeer(kind: .channel, id: 42)
    private var connection: Connection {
        Connection(id: id, name: "Fictional", service: .telegram, address: "Test listener", port: nil,
                   user: "71050007", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")
    }

    private func model() throws -> AppModel {
        let model = AppModel(isolatedRoot: root)
        let defaults = try #require(UserDefaults(suiteName: id.uuidString))
        model.offlinePlayback = OfflinePlaybackStore(root: root.appending(path: "Store"), defaults: defaults,
                                                   capacity: { _ in 1_000_000_000 })
        return model
    }

    private func clean() {
        UserDefaults.standard.removePersistentDomain(forName: id.uuidString)
        try? FileManager.default.removeItem(at: root)
    }

    private func scope(_ owner: String, peer: TelegramPeer) -> String {
        PlayedMusicPolicy.telegramScope(owner: owner, peer: peer, recording: "recording-1")
    }

    @discardableResult
    private func seed(_ model: AppModel, scope: String, bytes: Data = Data("sample01".utf8)) throws -> OfflinePlaybackEntry {
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let store = model.offlinePlayback
        let ticket = try store.begin(name: "Ferry.m4a", mediaKind: .audio, scope: scope, revision: hash,
                                     expectedBytes: Int64(bytes.count), stageExtension: "m4a")
        defer { store.abort(ticket.id) }
        try bytes.write(to: ticket.file)
        return try store.finish(ticket.id, verifiedBytes: Int64(bytes.count), contentDigest: hash)
    }

    @Test func upgradeKeepsTheOldNamespaceLimitAndManualReaderSeparateFromAutomaticCapture() throws {
        defer { clean() }
        #expect(PlayedMusicPolicy.manualAvailable == !OfflinePlaybackPilot.enabled)
        #if !DEBUG && !WHARF_VERIFY_PLAYED_MUSIC
        #expect(!PlayedMusicPolicy.available)
        #endif
        guard PlayedMusicPolicy.manualAvailable else { return }
        let first = try model()
        #expect(first.offlinePlayback.limitBytes == 4_000_000_000)
        first.offlinePlayback.setLimit(1_000_000_000)
        var dav = connection
        dav.id = UUID()
        dav.service = .webdav
        dav.address = "https://music.invalid/"
        first.connections = [dav, connection]
        first.saveConnections()
        let token = try #require(first.musicOwners.generation(dav.id, create: true))
        let oldKey = PlayedMusicPolicy.fingerprint([dav.id.uuidString, token.uuidString, dav.address, dav.user, "", ""])
        let oldOwner = "music1-" + String(oldKey.prefix(48)) + "-"
        let old = try seed(first, scope: oldOwner + PlayedMusicPolicy.fingerprint(["East", "Ferry.m4a"]))
        let cold = try model()
        cold.reconcileCachedMusic()
        #expect(cold.musicOwner(dav.id) == oldOwner)
        #expect(cold.musicOwner(id) == nil) // No new token on launch or lookup.
        #expect(cold.cachedMusicEntries.map(\.id) == [old.id])
        #expect(cold.offlinePlayback.limitBytes == 1_000_000_000)
        cold.offlinePlayback.setLimit(0)
        let off = try model()
        #expect(off.offlinePlayback.limitBytes == 0 && off.cachedMusicEntries.isEmpty)
    }

    @Test func invalidSavedOwnersAndMissingLocalSessionNeverAuthorizeSnapshots() throws {
        defer { clean() }
        guard PlayedMusicPolicy.manualAvailable else { return }
        let first = try model()
        for invalid in ["", "-1", "0", "01", "+1", " 1", "abc", "9223372036854775808"] {
            var bad = connection
            bad.user = invalid
            let rejected = try model()
            rejected.connections = [bad]
            #expect(rejected.musicOwner(id, create: true, refresh: true) == nil)
        }
        first.connections = [connection]
        first.saveConnections()
        let owner = try #require(first.musicOwner(id, create: true))
        try seed(first, scope: scope(owner, peer: peer))
        let cold = try model()
        cold.musicOwners = MusicCacheOwners(parent: root.appending(path: "Support"), telegramOwner: { _ in nil })
        #expect(cold.cachedMusicEntries.isEmpty)
        #expect(cold.musicOwner(id, create: true, refresh: true) == nil)
        // Even if cleanup was interrupted and the original account returns,
        // the old token must already be gone.
        let restored = try model()
        #expect(restored.musicOwner(id) == nil)
        let next = try #require(restored.musicOwner(id, create: true))
        #expect(next != owner)
        restored.reconcileCachedMusic()
        #expect(restored.offlinePlayback.entries.isEmpty)
    }

    @Test func lockedDeviceMasksRowsWithoutLosingTheOriginalOwner() throws {
        defer { clean() }
        guard PlayedMusicPolicy.manualAvailable else { return }
        let app = try model()
        app.connections = [connection]
        app.saveConnections()
        let owner = try #require(app.musicOwner(id, create: true))
        let entry = try seed(app, scope: scope(owner, peer: peer))
        let locked = try model()
        locked.musicOwners = MusicCacheOwners(parent: root.appending(path: "Support"), telegramOwner: { _ in
            throw OfflinePlaybackStoreError.storageUnavailable
        })
        locked.reconcileCachedMusic()
        #expect(locked.cachedMusicEntries.isEmpty)
        let unlocked = try model()
        unlocked.reconcileCachedMusic()
        #expect(unlocked.musicOwner(id) == owner)
        #expect(unlocked.cachedMusicEntries.map(\.id) == [entry.id])
    }

    @Test func failedTokenRemovalCannotReviveOnNextLaunch() throws {
        defer { clean() }
        guard PlayedMusicPolicy.manualAvailable else { return }
        let app = try model()
        app.connections = [connection]
        app.saveConnections()
        let owner = try #require(app.musicOwner(id, create: true))
        try seed(app, scope: scope(owner, peer: peer))
        let file = root.appending(path: "Support/wharf-music-owner-" + id.uuidString)
        let data = try Data(contentsOf: file)
        // A directory cannot be unlinked as a regular token. Simulate the
        // token becoming readable again without giving cleanup another turn.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(throws: OfflinePlaybackStoreError.storageUnavailable) { try app.invalidateCachedMusic(id) }
        try FileManager.default.removeItem(at: file)
        try data.write(to: file)
        let restarted = try model()
        #expect(restarted.musicOwner(id, create: true, refresh: true) == nil)
        #expect(restarted.cachedMusicEntries.isEmpty)
        try restarted.invalidateCachedMusic(id)
        let next = try #require(restarted.musicOwner(id, create: true))
        #expect(next != owner)
    }

    enum Loss: CaseIterable, Sendable { case closing, authFailure, revoked, replacement, removed, relinked }

    @Test(arguments: Loss.allCases)
    func lossCannotBeUndoneByReusingTheConnectionOrRelaunching(_ loss: Loss) async throws {
        defer { clean() }
        guard PlayedMusicPolicy.manualAvailable else { return }
        let app = try model()
        app.connections = [connection]
        app.saveConnections()
        let login = try #require(app.telegramBrowseSession(.connection(id)))
        let owner = try #require(app.musicOwner(id, create: true))
        let saved = try seed(app, scope: scope(owner, peer: peer))
        let document = app.localRoot.appending(path: saved.name)
        try Data("sample01".utf8).write(to: document)
        app.retireTelegramDirectoryOnAuthFailure(TelegramError.network, session: login)
        app.retireTelegramDirectoryOnAuthFailure(TelegramError.timeout, session: login)
        #expect(app.hasCachedMusic(for: id))
        switch loss {
        case .closing: app.telegramCache.closing.insert(id)
        case .authFailure: app.retireTelegramDirectoryOnAuthFailure(TelegramError.notSignedIn, session: login)
        case .revoked: await app.confirmTelegramRevocation(connection: id, owner: 71050007) { true }
        case .replacement: app.connections[0].user = "71050008"
        case .removed: app.connections = []
        case .relinked:
            try app.saveTelegramConnection(id: id, account: TelegramAccount(userID: 71050007, displayName: connection.address),
                                           name: connection.name)
        }
        #expect(app.musicConnection(for: saved.scope) == nil)
        #expect(app.musicOwner(id, refresh: true) == nil)
        #expect(app.offlinePlayback.entries.isEmpty)
        await app.localPlaylists.waitForPersistence()
        // Simulate a restart even if the old connections.json survived.
        let cold = try model()
        #expect(cold.musicOwner(id) == nil)
        let replacement = try #require(cold.musicOwner(id, create: true))
        #expect(replacement != owner)
        #expect(cold.musicConnection(for: saved.scope) == nil)
        #expect(cold.cachedMusicEntries.isEmpty)
        #expect(try Data(contentsOf: document) == Data("sample01".utf8))
    }

    @Test func staleRevocationCannotRetireAnotherLoginAndPeerLossIsScopedAcrossLaunches() async throws {
        defer { clean() }
        guard PlayedMusicPolicy.manualAvailable else { return }
        let first = try model()
        first.connections = [connection]
        first.saveConnections()
        let old = try #require(first.musicOwner(id, create: true))
        await first.confirmTelegramRevocation(connection: id, owner: 71050007) {
            first.telegramCache.invalidateBrowseSession(id)
            _ = first.musicOwner(id, create: true)
            return true
        }
        let owner = try #require(first.musicOwner(id))
        #expect(owner != old)
        let scoped = scope(owner, peer: peer)
        #expect(scoped == scope(owner, peer: TelegramPeer(kind: peer.kind, id: peer.id, accessHash: 987)))
        #expect(scoped.utf8.count <= 128)
        try seed(first, scope: scoped)
        let otherChat = TelegramPeer(kind: .user, id: peer.id)
        #if DEBUG
        let tone = root.appending(path: "Other.m4a")
        try await DebugMediaFixtures.writeAudio(to: tone, seconds: 8, frequency: 330, tags: [])
        let other = try seed(first, scope: scope(owner, peer: otherChat), bytes: Data(contentsOf: tone))
        #else
        let other = try seed(first, scope: scope(owner, peer: otherChat))
        #endif
        let cold = try model()
        #expect(cold.cachedMusicEntries.count == 2)
        var chat = TelegramChat(peer: peer, kind: .channel, title: "Fiction", isArchived: false,
                                isForum: true, isProtected: false, canSendMedia: false)
        cold.rememberTelegramChat(chat, connection: id)
        #expect(cold.cachedMusicEntries.count == 2)
        chat.isProtected = true
        cold.rememberTelegramChat(chat, connection: id)
        #expect(cold.cachedMusicEntries.map(\.id) == [other.id])
        let next = try model()
        #expect(next.cachedMusicEntries.map(\.id) == [other.id])
        #if DEBUG
        let player = PlaybackController(model: next)
        player.player.isMuted = true
        defer { player.close() }
        let viewer = ViewerCenter(model: next, playback: player)
        try await viewer.openCachedMusic(other.id)
        let deadline = ContinuousClock.now + .seconds(10)
        while player.elapsed < 0.3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.elapsed >= 0.3 && player.offlineEntryID == other.id)
        next.revokeTelegramMusic(id, peer: peer)
        #expect(player.isActive && player.offlineEntryID == other.id)
        #endif
    }

    @Test func transportRestrictionsMatchTheOriginalLoginAndExactScope() async throws {
        defer { clean() }
        let app = try model()
        app.connections = [connection]
        app.saveConnections()
        let old = try #require(app.telegramBrowseSession(.connection(id)))
        var replacement: OfflinePlaybackEntry?
        await app.confirmTelegramRestriction(old, peer: peer, messageID: nil) {
            app.telegramCache.invalidateBrowseSession(id)
            if let owner = app.musicOwner(id, create: true) {
                replacement = try? seed(app, scope: scope(owner, peer: peer))
            }
            return true
        }
        let neighbor = try #require(replacement)
        let login = try #require(app.telegramBrowseSession(.connection(id)))
        let owner = try #require(app.musicOwner(id, create: true))
        let message = TelegramMediaID(folder: TelegramFolder(peer: peer, topicID: 4), messageID: 18, attachment: "document:9")
        let key = PlayedMusicPolicy.telegramScope(owner: owner, media: message, revision: "original")
        try seed(app, scope: key)
        let other = try seed(app, scope: scope(owner, peer: TelegramPeer(kind: .user, id: peer.id)))
        await app.confirmTelegramRestriction(old, peer: peer, messageID: nil) { true }
        await app.confirmTelegramRestriction(login, peer: peer, messageID: nil) { false }
        let mismatch = TelegramBrowseSession(connection: id, account: "71050008", generation: login.generation)
        await app.confirmTelegramRestriction(mismatch, peer: peer, messageID: nil) { true }
        #expect(app.cachedMusicEntries.count == 3)
        await app.confirmTelegramRestriction(login, peer: peer, messageID: message.messageID) { true }
        #expect(Set(app.cachedMusicEntries.map(\.id)) == [neighbor.id, other.id])
        await app.confirmTelegramRestriction(login, peer: peer, messageID: nil) { true }
        #expect(app.cachedMusicEntries.map(\.id) == [other.id])
        let cold = try model()
        #expect(cold.cachedMusicEntries.map(\.id) == [other.id])
    }

    @Test func protectedMessageRetiresAllItsVersionsAndFencesItsStageButKeepsNeighbors() throws {
        defer { clean() }
        guard PlayedMusicPolicy.manualAvailable else { return }
        let app = try model()
        app.connections = [connection]
        app.saveConnections()
        let owner = try #require(app.musicOwner(id, create: true))
        let folder = TelegramFolder(peer: peer)
        let original = TelegramMediaID(folder: folder, messageID: 82159002, attachment: "document:71293002")
        let edited = TelegramMediaID(folder: TelegramFolder(peer: peer, topicID: 3), messageID: original.messageID,
                                     attachment: "document:71293003")
        let neighbor = TelegramMediaID(folder: folder, messageID: original.messageID + 1, attachment: original.attachment)
        let first = PlayedMusicPolicy.telegramScope(owner: owner, media: original, revision: "first")
        let second = PlayedMusicPolicy.telegramScope(owner: owner, media: original, revision: "second")
        let third = PlayedMusicPolicy.telegramScope(owner: owner, media: edited, revision: "third")
        #expect(first != second && first.utf8.count <= 128)
        #expect(first.hasPrefix(PlayedMusicPolicy.telegramPeerPrefix(owner: owner, peer: peer)))
        try seed(app, scope: first)
        try seed(app, scope: second)
        let other = try seed(app, scope: PlayedMusicPolicy.telegramScope(owner: owner, media: neighbor, revision: "first"))
        let store = app.offlinePlayback
        let ticket = try store.begin(name: "Ferry.m4a", mediaKind: .audio, scope: third,
                                     revision: PlayedMusicPolicy.fingerprint([third]), expectedBytes: 8, stageExtension: "m4a")
        app.telegramMusicStage = (ticket.id, third)
        app.revokeTelegramMessage(id, media: original)
        #expect(!store.isAdmitted(ticket.id))
        store.abort(ticket.id)
        #expect(app.cachedMusicEntries.map(\.id) == [other.id])
        let next = try model()
        #expect(next.cachedMusicEntries.map(\.id) == [other.id])
    }

    #if DEBUG
    @Test(arguments: ["end", "peer", "message", "logout"])
    func clearedLeaseSurvivesOnlyThisPlayAndOnlyWhileAuthorized(_ event: String) async throws {
        defer { clean() }
        guard PlayedMusicPolicy.manualAvailable else { return }
        let app = try model()
        app.connections = [connection]
        let owner = try #require(app.musicOwner(id, create: true))
        let audio = root.appending(path: "Tone.m4a")
        let cover = AVMutableMetadataItem()
        cover.identifier = .iTunesMetadataCoverArt
        cover.dataType = kCMMetadataBaseDataType_JPEG as String
        cover.value = DebugMediaFixtures.albumArt(title: "Tone", hue: 0.6) as NSData
        try await DebugMediaFixtures.writeAudio(to: audio, seconds: 8, frequency: 440, tags: [cover])
        let media = TelegramMediaID(folder: TelegramFolder(peer: peer), messageID: 15, attachment: "document:9")
        let key = PlayedMusicPolicy.telegramScope(owner: owner, media: media, revision: "first")
        let saved = try seed(app, scope: key, bytes: Data(contentsOf: audio))
        let player = PlaybackController(model: app)
        player.player.isMuted = true
        defer { player.close() }
        let viewer = ViewerCenter(model: app, playback: player)
        try await viewer.openCachedMusic(saved.id)
        let deadline = ContinuousClock.now + .seconds(8)
        while player.artwork == nil || player.elapsed < 0.25, player.isActive, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(player.phase == .ready && player.player.timeControlStatus == .playing)
        let retained = try #require(player.artworkForNowPlaying())
        // Confirm a real cover is delivered first. Clearing its cache entry
        // then retires artwork and lyrics; only the audio lease may survive.
        try #require(retained.image(at: CGSize(width: 96, height: 96))?.cgImage != nil)
        if event == "message" { player.pause() }
        viewer.surface = nil
        app.offlinePlayback.clear()
        await #expect(throws: OfflinePlaybackStoreError.notCached) { try await viewer.openCachedMusic(saved.id) }
        #expect(player.offlineEntryID == saved.id)
        let retireBy = ContinuousClock.now + .seconds(1)
        while player.artwork != nil && .now < retireBy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(player.artwork == nil && player.offlineLyrics == nil && player.artworkForNowPlaying() == nil)
        #expect(retained.image(at: CGSize(width: 64, height: 64))?.cgImage == nil)
        switch event {
        case "end":
            let item = try #require(player.player.currentItem)
            let start = player.elapsed, limit = ContinuousClock.now + .seconds(3)
            while player.elapsed < start + 0.25, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(25)) }
            #expect(player.elapsed >= start + 0.25 && player.player.currentItem === item)
            // Observe real EOF rather than injecting a notification into a paused player.
            let finish = ContinuousClock.now + .seconds(12)
            while player.isActive, ContinuousClock.now < finish { try await Task.sleep(for: .milliseconds(50)) }
            #expect(CMTimeGetSeconds(item.currentTime()) >= 7.5)
        case "peer": app.revokeTelegramMusic(id, peer: peer)
        case "message": app.revokeTelegramMessage(id, media: media)
        default: app.telegramCache.closing.insert(id)
        }
        #expect(!player.isActive && player.offlineEntryID == nil)
        #expect(player.player.currentItem == nil && player.artwork == nil)
        #expect(retained.image(at: CGSize(width: 32, height: 32))?.cgImage == nil)
        viewer.playback.play()
        #expect(!player.isActive)
    }
    #endif
}
