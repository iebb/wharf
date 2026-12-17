import CryptoKit
import Darwin
import Foundation
import Testing
@testable import Wharf

@MainActor
struct PlayedMusicCaptureTests {
    private let id = UUID()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let suite = "played-music-tests." + UUID().uuidString
    private var source: Connection {
        Connection(id: id, name: "Archive", service: .webdav, address: "https://music.invalid/dav/", port: nil,
                   user: "listener", share: "", startFolder: "Albums", guest: false, usesPrivateKey: false,
                   hostKey: "", fingerprint: "")
    }

    private func file(_ name: String = "Track.flac", in folder: String = "East", size: Int64? = 8) -> FileRef {
        FileRef(location: .connection(id), directory: folder, name: name, size: size)
    }

    @Test func requiresAuthorizedStreamNotQueueOrLocalCopy() {
        var spec = EngineSpec(kind: "webdav", user: source.user, url: source.address)
        for name in ["Track.flac", "Track.MP3", "Track.m4a"] { #expect(PlayedMusicPolicy.accepts(file(name), spec)) }
        for name in ["film.mp4", "song.m4p", "song.m3u8", "../track.mp3", "track.mp3?x"] {
            #expect(!PlayedMusicPolicy.accepts(file(name), spec))
        }
        #expect(!PlayedMusicPolicy.accepts(file(size: nil), spec))
        #expect(!PlayedMusicPolicy.accepts(file(size: 0), spec))
        #expect(!PlayedMusicPolicy.accepts(file(in: "../Albums"), spec))
        for kind in ["telegram", "email", "local", "sftp", "s3"] {
            var other = spec
            other.kind = kind
            #expect(!PlayedMusicPolicy.accepts(file(), other))
        }
        for address in ["http://music.invalid/", "https://music.invalid/?auth=none", "https://user@music.invalid/"] {
            spec.url = address
            #expect(!PlayedMusicPolicy.accepts(file(), spec))
        }
    }

    @Test func separatesFolderAccountAndExactPathBytes() {
        let owner = PlayedMusicPolicy.ownerPrefix(connection: source, generation: id)
        let east = PlayedMusicPolicy.scope(owner: owner, file: file())
        #expect(east.utf8.count <= 128)
        #expect(!east.contains("Track"))
        #expect(!east.contains(source.user))
        #expect(east != PlayedMusicPolicy.scope(owner: owner, file: file(in: "West")))
        #expect(PlayedMusicPolicy.scope(owner: owner, file: file("é.mp3")) !=
                PlayedMusicPolicy.scope(owner: owner, file: file("e\u{301}.mp3")))
        #expect(owner != PlayedMusicPolicy.ownerPrefix(connection: source, generation: UUID()))
        var copy = source
        copy.name = "Personal"
        #expect(owner == PlayedMusicPolicy.ownerPrefix(connection: copy, generation: id))
        copy.user = "other"
        #expect(owner != PlayedMusicPolicy.ownerPrefix(connection: copy, generation: id))
    }

    @Test func relaunchAndCredentialChange() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let authority = MusicCacheOwners(parent: directory)
        let generation = try #require(authority.generation(id, create: true))
        let next = MusicCacheOwners(parent: directory)
        #expect(next.generation(id) == generation)
        try next.revoke(id)
        #expect(authority.generation(id, refresh: true) == nil)
        #expect(MusicCacheOwners(parent: directory).generation(id) == nil)
        let fresh = try #require(next.generation(id, create: true))
        #expect(fresh != generation)
    }

    @Test func descriptorHeadroomAndCancellation() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = OfflinePlaybackStore(root: directory.appendingPathComponent("private"), defaults: defaults, capacity: { _ in 16 })
        store.setLimit(8)
        let provisional = String(repeating: "a", count: 64)
        #expect(throws: OfflinePlaybackStoreError.insufficientSpace) {
            try store.begin(name: "Test.mp3", mediaKind: .audio, scope: "scope", revision: provisional,
                            expectedBytes: 8, diskHeadroom: 9, stageExtension: "mp3")
        }
        let stage = try store.begin(name: "Test.mp3", mediaKind: .audio, scope: "scope", revision: provisional,
                                    expectedBytes: 8, diskHeadroom: 8, stageExtension: "mp3")
        let fd = try store.openCaptureFile(stage)
        #expect(fd >= 0)
        #expect(throws: (any Error).self) { try store.openCaptureFile(stage) }
        store.clear()
        #expect(!store.isAdmitted(stage.id))
        Darwin.close(fd)
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.finish(stage.id, verifiedBytes: 8, contentDigest: provisional) }
        #expect(store.entries.isEmpty)
        #expect(store.limitBytes == 8)
    }

    @Test func detectsSameLengthSwapAfterRelaunch() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("private")
        let store = OfflinePlaybackStore(root: root, defaults: defaults, capacity: { _ in 1024 })
        let bytes = Data("sample01".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let stage = try store.begin(name: "Test.flac", mediaKind: .audio, scope: "local-test", revision: String(repeating: "0", count: 64),
                                    expectedBytes: 8, stageExtension: "flac")
        try bytes.write(to: stage.file)
        let entry = try store.finish(stage.id, verifiedBytes: 8, contentDigest: digest)
        #expect(entry.revision == digest)
        let fresh = OfflinePlaybackStore(root: root, defaults: defaults)
        let lease = try fresh.acquire(entry.id)
        let url = try lease.validatedURL()
        let before = await MusicPayload.matches(url: url, size: 8, digest: digest)
        #expect(before)
        try Data("sample02".utf8).write(to: url)
        let after = await MusicPayload.matches(url: url, size: 8, digest: digest)
        #expect(!after)
    }
}
