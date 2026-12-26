import AVFoundation
import CryptoKit
import Foundation
import os
import WharfTelegram
import XCTest
@testable import Wharf

final class CachedMusicSearchTests: XCTestCase {
    private func track(_ title: String, artist: String? = nil) -> CachedMusicTrack {
        CachedMusicTrack(id: UUID(), filename: "Track.flac", insertedAt: Date(timeIntervalSince1970: 1_700_000_000),
                         title: title, artist: artist, duration: 90, thumbnail: nil)
    }

    func testEveryWordMustMatchTheDisplayedTitleOrArtistInEitherOrder() {
        let tagged = track(" Café ", artist: " June\n")
        let other = track("Morning Ferry", artist: "June")
        let fallback = track(" \n", artist: " ")
        let rows = CachedMusicTrack.identified([tagged, other, fallback])
        func ids(_ query: String) -> [UUID] { CachedMusicTrack.matching(query, in: rows).map(\.id) }

        XCTAssertEqual(ids("\n ＡＦＥ  \tUn "), [tagged.id])
        XCTAssertEqual(ids("un\nafe"), [tagged.id])
        XCTAssertEqual(ids("JUN"), [tagged.id, other.id])
        XCTAssertTrue(ids("cafe ferry").isEmpty)
        XCTAssertEqual(ids("rack"), [fallback.id])
        XCTAssertTrue(ids("flac").isEmpty)
    }

    func testBlankQueryAndMatchesKeepOriginalOrderAndFullListCopyLabels() {
        let rows = CachedMusicTrack.identified([track("Harbor"), track("After the Rain"), track("Harbor")])
        for blank in ["", " \t\n "] {
            XCTAssertEqual(CachedMusicTrack.matching(blank, in: rows).map(\.id), rows.map(\.id))
        }
        let copies = CachedMusicTrack.matching("arb", in: rows)
        XCTAssertEqual(copies.map(\.id), [rows[0].id, rows[2].id])
        XCTAssertEqual(Set(copies.compactMap(\.distinction)).count, 2)
        XCTAssertEqual(copies.map(\.distinction), [rows[0].distinction, rows[2].distinction])
        XCTAssertEqual(CachedMusicTrack.matching("arb", in: [rows[2]]).first?.distinction, rows[2].distinction)
    }

    func testRemovalFocusStaysWithinMatchesAndClearsAfterTheOnlyMatchIsRemoved() throws {
        let prior = track("Morning Ferry", artist: "June"), target = track("Harbor", artist: "June")
        let hidden = track("After the Rain"), next = track("Signal Hill", artist: "June")
        var rows = CachedMusicTrack.identified([prior, target, hidden, next])
        func ids(_ query: String) -> [UUID] { CachedMusicTrack.matching(query, in: rows).map(\.id) }

        let anchor = try XCTUnwrap(CachedMusicReturnAnchor(target: target.id, in: ids("June")))
        let only = try XCTUnwrap(CachedMusicReturnAnchor(target: target.id, in: ids("Harbor")))
        XCTAssertNil(CachedMusicReturnAnchor(target: hidden.id, in: ids("June")))
        XCTAssertEqual(anchor.resolve(in: ids("June")), target.id) // Cancel
        rows.removeAll { $0.id == target.id }
        XCTAssertEqual(anchor.resolve(in: ids("June")), next.id)
        XCTAssertTrue(ids("Harbor").isEmpty)
        XCTAssertNil(only.resolve(in: ids("Harbor")))
        rows.removeAll { $0.id == next.id }
        XCTAssertEqual(anchor.resolve(in: ids("June")), prior.id)
    }

    @MainActor
    func testOwnerLossHidesIndexedMatchesEvenWhenTheSameTrackIsCachedAgain() throws {
        let library = try Library()
        defer { library.clean() }
        let old = try library.cache("Morning Ferry")
        let owners = library.model.cachedMusicSnapshot.owners
        let request = CachedMusicRequest(track: old)
        XCTAssertEqual(library.matches("ferry").map(\.id), [old])

        try library.model.musicOwners.revoke(library.connection)
        XCTAssertEqual(library.model.offlinePlayback.entries.map(\.id), [old]) // Not yet pruned.
        XCTAssertTrue(library.matches("ferry").isEmpty)
        let replacement = try library.cache("Morning Ferry")
        XCTAssertNotEqual(library.model.cachedMusicSnapshot.owners, owners)
        let current = library.matches("ferry")
        XCTAssertEqual(current.map(\.id), [replacement])
        XCTAssertNil(request.resolve(in: current, current: request))
    }

    #if DEBUG
    @MainActor
    func testPlayingFilteredCopyUsesItsLeasedFileWithoutRemoteRequests() async throws {
        let library = try Library()
        defer { library.clean() }
        let url = library.root.appending(path: "Tone.m4a")
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 8, frequency: 440, tags: [])
        let bytes = try Data(contentsOf: url)
        let target = try library.cache("Morning Ferry", bytes: bytes)
        _ = try library.cache("Signal Hill", message: 22, bytes: bytes) // Same filename, different copy.
        let lease = try library.model.offlinePlayback.acquire(target)
        let expectedURL = try lease.validatedURL()
        lease.release()

        let requests = OSAllocatedUnfairLock(initialState: 0)
        let reject: @Sendable () -> CancellationError = {
            requests.withLock { $0 += 1 }
            return CancellationError()
        }
        library.model.transferStart = { _ in throw reject() }
        let player = PlaybackController(model: library.model, telegramCoverFetch: { _, _, _, _, _ in throw reject() },
                                        telegramOpen: { _, _, _, _ in throw reject() })
        player.player.isMuted = true
        defer { player.close() }
        let viewer = ViewerCenter(model: library.model, playback: player) { _ in throw reject() }
        let results = library.matches("june ferry")
        XCTAssertEqual(results.map(\.id), [target])
        let selected = try XCTUnwrap(results.first)
        try await viewer.openCachedMusic(selected.id)
        let deadline = ContinuousClock.now + .seconds(8)
        while !(player.player.currentTime().seconds > 0.1), player.isActive, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThan(player.player.currentTime().seconds, 0.1)
        XCTAssertEqual(player.phase, .ready)
        XCTAssertEqual(player.offlineEntryID, target)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, expectedURL)
        XCTAssertNil(player.session)
        XCTAssertNil(player.current)
        XCTAssertEqual(requests.withLock { $0 }, 0)
    }
    #endif

    @MainActor
    func testEmptyAndDisabledCacheReturnNoResults() throws {
        let library = try Library()
        defer { library.clean() }
        let store = library.model.offlinePlayback
        XCTAssertGreaterThan(store.limitBytes, 0)
        XCTAssertTrue(library.matches("ferry").isEmpty)
        let id = try library.cache("Morning Ferry")
        XCTAssertEqual(library.matches("ferry").map(\.id), [id])
        store.setLimit(0)
        XCTAssertEqual(store.limitBytes, 0)
        XCTAssertTrue(library.model.cachedMusicSnapshot.owners.isEmpty)
        XCTAssertTrue(library.matches("ferry").isEmpty)
        XCTAssertTrue(library.matches("").isEmpty)
    }

    @MainActor
    private struct Library {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let connection = UUID()
        let model: AppModel

        init() throws {
            try XCTSkipUnless(PlayedMusicPolicy.manualAvailable)
            let suite = connection.uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            model = AppModel(isolatedRoot: root)
            model.offlinePlayback = OfflinePlaybackStore(root: root.appending(path: "Store"), defaults: defaults,
                                                        capacity: { _ in 1_000_000_000 })
            model.connections = [Connection(id: connection, name: "Fixture", service: .telegram, address: "Test listener",
                                            port: nil, user: "101", share: "", startFolder: "", guest: false,
                                            usesPrivateKey: false, hostKey: "", fingerprint: "")]
        }

        func clean() {
            UserDefaults.standard.removePersistentDomain(forName: connection.uuidString)
            try? FileManager.default.removeItem(at: root)
        }

        func matches(_ query: String) -> [CachedMusicTrack] {
            CachedMusicTrack.matching(query, in: CachedMusicTrack.rows(from: model.cachedMusicEntries))
        }

        func cache(_ title: String, message: Int32 = 21, bytes: Data = Data("sample01".utf8)) throws -> UUID {
            let owner = try XCTUnwrap(model.musicOwner(connection, create: true))
            let folder = TelegramFolder(peer: TelegramPeer(kind: .channel, id: 42))
            let media = TelegramMediaID(folder: folder, messageID: message, attachment: "document:22")
            let scope = PlayedMusicPolicy.telegramScope(owner: owner, media: media, revision: "sample")
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let size = Int64(bytes.count), store = model.offlinePlayback
            let ticket = try store.begin(name: "Track.m4a", mediaKind: .audio, scope: scope, revision: digest,
                                         expectedBytes: size, stageExtension: "m4a")
            defer { store.abort(ticket.id) }
            try bytes.write(to: ticket.file)
            let info = CachedMusicInfo(title: title, artist: "June", duration: 8, thumbnail: nil)
            return try store.finish(ticket.id, verifiedBytes: size, contentDigest: digest, musicInfo: info).id
        }
    }
}
