import Foundation
import Testing
import WharfTelegram
@testable import Wharf

@MainActor
struct CachedMusicReleaseUITests {
    @Test func removalReturnsToTheTargetOrNearestSurvivorInTheOriginalOrder() throws {
        let first = UUID(), previous = UUID(), target = UUID(), next = UUID(), last = UUID()
        let ids = [first, previous, target, next, last]
        let anchor = try #require(CachedMusicReturnAnchor(target: target, in: ids))
        #expect(anchor.resolve(in: ids) == target)
        #expect(anchor.resolve(in: [previous, last, next]) == next)
        #expect(anchor.resolve(in: [first, previous, last]) == last)
        #expect(anchor.resolve(in: [first, previous]) == previous)
        #expect(anchor.resolve(in: []) == nil)
        #expect(CachedMusicReturnAnchor(target: UUID(), in: ids) == nil)
    }

    @Test func reducingTheLimitWarnsBeforeStoppingAnUnfinishedTransfer() throws {
        let suite = UUID().uuidString
        let root = URL.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = OfflinePlaybackStore(root: root, defaults: defaults, capacity: { _ in 1_000 })
        let ticket = try store.begin(name: "Ferry.m4a", mediaKind: .audio, scope: "fixture",
                                     revision: String(repeating: "a", count: 64), expectedBytes: 100)
        defer { store.abort(ticket.id) }
        func request(_ limit: Int64) -> CachedMusicConfirmation? {
            CachedMusicConfirmation.changingLimit(to: limit, in: store, stopsTransfer: store.hasAdmittedWriter)
        }
        #expect(request(8_000_000_000) == nil)
        #expect(request(0) == .turnOff)
        let reduction = try #require(request(1_000_000_000))
        #expect(reduction == .stopTransfer(1_000_000_000))
        let stop = String(localized: "This also stops the current cache transfer.")
        let play = String(localized: "The current track will keep playing.")
        #expect(reduction.message(playing: false, stopsTransfer: true).hasSuffix(stop))
        let clear = CachedMusicConfirmation.clear
        #expect(clear.message(playing: true, stopsTransfer: true).hasSuffix("\(stop) \(play)"))
        #expect(!clear.message(playing: false, stopsTransfer: false).contains(stop))
        #expect(store.isAdmitted(ticket.id) && store.entries.isEmpty && store.limitBytes == 4_000_000_000)
    }

    @Test func telegramDepartureDescribesOnlyThisLoginAndKeepsDocumentsSeparate() async throws {
        guard PlayedMusicPolicy.manualAvailable else { return }
        let suite = UUID().uuidString
        let root = URL.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(isolatedRoot: root)
        let store = OfflinePlaybackStore(root: root.appending(path: "Store"), defaults: defaults, capacity: { _ in 1_000 })
        model.offlinePlayback = store
        let account = Connection(id: UUID(), name: "Fictional", service: .telegram, address: "Listener", port: nil,
                                 user: "7001", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")
        var other = account
        other.id = UUID()
        other.user = "7002"
        model.connections = [account, other]
        await model.localPlaylists.waitForPersistence()
        let signOut = TelegramDeparture(account, removing: false, in: model)
        let remove = TelegramDeparture(account, removing: true, in: model)
        let unrelated = TelegramDeparture(other, removing: false, in: model)
        let opening = String(localized: "You'll need to sign in again to browse this account in Wharf.")
        let saved = String(localized: "Files you downloaded or copied elsewhere will stay there.")
        let copies = String(localized: "Wharf will remove this account’s cached tracks from this device.")
        let playlists = String(localized: "Your playlists will no longer include tracks from this account.")
        #expect(signOut.message(in: model) == "\(opening) \(saved)")
        #expect(model.musicOwner(account.id) == nil)

        let login = try #require(signOut.session)
        let owner = try #require(model.musicOwner(account.id, create: true))
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 42))
        let media = TelegramMediaID(folder: folder, messageID: 21, attachment: "document:22")
        let scope = PlayedMusicPolicy.telegramScope(owner: owner, media: media, revision: "sample")
        let ticket = try store.begin(name: "Ferry.m4a", mediaKind: .audio, scope: scope,
                                     revision: String(repeating: "a", count: 64), expectedBytes: 4)
        defer { store.abort(ticket.id) }
        #expect(signOut.message(in: model) == "\(opening) \(saved)")
        // This test needs only an indexed entry, never a decoder or a provider.
        try Data([1, 2, 3, 4]).write(to: ticket.file)
        _ = try store.finish(ticket.id, verifiedBytes: 4)
        #expect(signOut.message(in: model) == "\(opening) \(copies) \(saved)")

        let directory = try TelegramRoute.folder(folder).component()
        let handle = try TelegramRoute.media(media).component()
        let binding = TelegramMusicBinding(session: login, directory: directory, handle: handle, revision: "sample",
                                           token: UUID(), isCurrent: { true })
        let audio = EngineAudioMetadata(title: "Ferry", artist: nil, duration: 8, artworkKey: nil, revisionKey: "sample",
                                        binding: binding, allowsPlaylist: true)
        let file = FileRef(location: .connection(account.id), directory: directory, name: "Ferry.m4a", size: 4,
                           handle: handle, audio: audio)
        let track = try #require(model.localPlaylists.track(for: file))
        try await model.localPlaylists.create(name: "Example", adding: track)
        let removal = String(localized: "This removes the saved connection from Wharf.")
        #expect(remove.message(in: model) == "\(removal) \(copies) \(playlists) \(saved)")
        #expect(unrelated.message(in: model) == "\(opening) \(saved)")
        #expect(model.musicOwner(other.id) == nil)
        store.clear()
        #expect(signOut.message(in: model) == "\(opening) \(playlists) \(saved)")
        model.telegramCache.invalidateBrowseSession(account.id)
        #expect(!remove.isCurrent(in: model) && signOut.message(in: model).isEmpty)
    }
}
