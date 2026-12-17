import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct TrackRowSourceTests {
    @Test func artworkAndLoadingFollowTheExactCacheRevisionNotTheQueueEntry() {
        let server = LocationRef.connection(UUID())
        func file(_ name: String = "Café.mp3", size: Int64 = 512, modified: String = "a") -> FileRef {
            FileRef(location: server, directory: "Recordings", name: name, size: size, modTime: modified)
        }
        let row = TrackRowSource(file: file(), telegram: false)
        #expect(row.slotKey == row.file.musicCacheKey)
        #expect(row.matches(file())) // New queue UUID, same recording.
        #expect(!row.matches(nil))
        #expect(!row.matches(file(size: 513)))
        #expect(!row.matches(file(modified: "b")))
        #expect(row.slotKey != TrackRowSource(file: file(modified: "b"), telegram: false).slotKey)

        // Swift strings compare equal, but a server may store both spellings.
        let other = file("Cafe\u{301}.mp3")
        #expect(other.openPath == row.file.openPath)
        #expect(!row.matches(other))
    }

    @Test func telegramRowsSkipSlotsAndRequireTheListedAttachmentRevision() {
        let server = LocationRef.connection(UUID())
        func file(_ handle: String, revision: String) -> FileRef {
            let audio = EngineAudioMetadata(title: "Take", artist: nil, duration: 30, artworkKey: nil, revisionKey: revision)
            return FileRef(location: server, directory: "Chat", name: "Same.mp3", size: 512, handle: handle, audio: audio)
        }
        let row = TrackRowSource(file: file("message-1", revision: "a"), telegram: true)
        #expect(row.slotKey == nil)
        #expect(row.matches(file("message-1", revision: "a")))
        #expect(!row.matches(file("message-1", revision: "b")))
        #expect(!row.matches(file("message-2", revision: "a")))
    }
}
