import Foundation
import Testing
@testable import Wharf

struct LyricsTests {
    @Test func repeatedTimestampsOffsetsAndWordTimingStayInSync() {
        let parsed = LRCParser.lines(from: """
        [ar:Artist]
        [offset:-500]
        [00:10.50][00:20.500]<00:10.500>Repeated <00:11.0>line
        [00:02.25]Earlier
        [00:25.00]
        [00:30]Last line
        """)
        #expect(parsed.isSynced)
        #expect(parsed.lines.map(\.time) == [1.75, 10, 20, 24.5, 29.5])
        #expect(parsed.lines.map(\.text) == ["Earlier", "Repeated line", "Repeated line", "", "Last line"])
        #expect(Set(parsed.lines.map(\.id)).count == parsed.lines.count)
    }

    @Test func plainLyricsNeverAcquireInventedTiming() {
        let parsed = LRCParser.lines(from: "[ti:Title]\r\nFirst line\r\n\r\nSecond line")
        #expect(!parsed.isSynced)
        #expect(parsed.lines.map(\.text) == ["First line", "Second line"])
        #expect(parsed.lines.allSatisfy { $0.time == nil })
        #expect(LRCParser.lines(from: "[ar:Artist]\n[offset:120]").lines.isEmpty)
    }

    @Test func BOMAndEmptyTimedFiles() {
        let parsed = LRCParser.lines(from: "\u{FEFF}[00:02]First line")
        #expect(parsed.isSynced)
        #expect(parsed.lines.first?.time == 2)
        #expect(parsed.lines.first?.text == "First line")
        #expect(LRCParser.lines(from: "[00:01]\n[00:20]").lines.isEmpty)
    }

    @Test func hourTimestampsAndNegativeOffsetClampAtZero() {
        let parsed = LRCParser.lines(from: "[offset:-1500]\n[00:01]Start\n[01:02:03.125]Long recording")
        #expect(parsed.lines.map(\.time) == [0, 3721.625])
    }

    @Test func metadataRequestHasOnlyFourAllowedValues() throws {
        let metadata = LyricsMetadata(title: "Song & artist_name=private", artist: "Artist / Guest", album: "Album + bonus", duration: 233.4)
        let request = try LRCLIBProvider.request(metadata: metadata, serverURL: URL(string: "https://lyrics.example/api/?ignored=secret#fragment")!)
        let url = try #require(request.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let values = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(url.path == "/api/get")
        #expect(values == ["track_name": metadata.title, "artist_name": metadata.artist, "album_name": metadata.album, "duration": "233"])
        #expect(components.user == nil && components.password == nil && components.fragment == nil)
        #expect(request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
    }

    @Test func searchFallbackCannotAddFilenameOrAccountFields() throws {
        let metadata = LyricsMetadata(title: "Song", artist: "Artist", album: "Album", duration: 200)
        let request = try LRCLIBProvider.request(metadata: metadata, serverURL: LyricsServerConfiguration.defaultURL, search: true)
        let url = try #require(request.url)
        let fields = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(url.path == "/api/search")
        #expect(Set(fields.map(\.name)) == Set(["track_name", "artist_name"]))
    }

    @Test func credentialsAndNonHTTPSLyricsServersAreRejected() throws {
        #expect(LyricsServerConfiguration.normalizedURL(from: "http://lyrics.example") == nil)
        #expect(LyricsServerConfiguration.normalizedURL(from: "https://account:password@lyrics.example") == nil)
        #expect(LyricsServerConfiguration.normalizedURL(from: "lyrics.example/api/")?.absoluteString == "https://lyrics.example/api")
        #expect(throws: (any Error).self) {
            try LRCLIBProvider.request(metadata: LyricsMetadata(title: "Song", artist: "", album: "", duration: 1), serverURL: URL(string: "https://account:password@lyrics.example")!)
        }
    }

    @Test func missingTitleNeverFallsBackToAPathOrURL() {
        for title in ["", "  ", "/Music/private/song.mp3", "sftp://user:password@host/song.mp3", "C:\\Music\\song.mp3"] {
            #expect(throws: (any Error).self) {
                try LRCLIBProvider.request(metadata: LyricsMetadata(title: title, artist: "Artist", album: "Album", duration: 200), serverURL: LyricsServerConfiguration.defaultURL)
            }
        }
    }

    @Test func metadataURLsAreNotForwardedInOtherTags() throws {
        let metadata = LyricsMetadata(title: "Song", artist: "https://user:password@host/private", album: "/Private/Account", duration: .infinity)
        let request = try LRCLIBProvider.request(metadata: metadata, serverURL: LyricsServerConfiguration.defaultURL)
        let url = try #require(request.url)
        let fields = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(!fields.contains { $0.name == "duration" })
        #expect(fields.first { $0.name == "artist_name" }?.value == "")
        #expect(fields.first { $0.name == "album_name" }?.value == "")
    }
}
