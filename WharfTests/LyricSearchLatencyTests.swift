#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import Foundation
import Testing
@testable import Wharf

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct LyricSearchLatencyTests {
    /// Exercise the real provider fallback, but never open a connection. Even
    /// cancellation leaves the reply pending until the test releases it.
    @MainActor private final class HeldSearch {
        private var reply: (@Sendable (Result<LyricsHTTPResponse, any Error>) -> Void)?
        private(set) var cancelled = false
        private(set) var paths: [String] = []
        var held: Bool { reply != nil }

        func start(_ request: URLRequest, finish: @escaping @Sendable (Result<LyricsHTTPResponse, any Error>) -> Void) -> @MainActor () -> Void {
            paths.append(request.url?.path ?? "")
            switch paths {
            case ["/api/get"]:
                finish(.success(LyricsHTTPResponse(statusCode: 404)))
            case ["/api/get", "/api/search"]:
                reply = finish
                return { self.cancelled = true }
            default:
                Issue.record("Unexpected lyric request")
                finish(.failure(CancellationError()))
            }
            return {}
        }

        func release() {
            reply?(.success(LyricsHTTPResponse(statusCode: 200, data: Data("[]".utf8))))
            reply = nil
        }
    }

    enum Ending: Sendable { case noMatch, skip, close }

    @Test(arguments: [Ending.noMatch, .skip, .close])
    func transportDoesNotWaitForLyrics(_ ending: Ending) async throws {
        let suite = UUID().uuidString
        let root = URL.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(isolatedRoot: root)
        // Dot files stay out of playback history and the saved-lyrics shelf.
        let song = FileRef(location: .local, directory: "", name: ".first.m4a", size: nil)
        let next = FileRef(location: .local, directory: "", name: ".second.m4a", size: nil)
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = "Quiet Basin" as NSString
        try await DebugMediaFixtures.writeAudio(to: model.localRoot.appending(path: song.name), seconds: 20,
                                                frequency: 0, tags: [title])
        if ending == .skip {
            // No title, embedded words or sidecar: the next song needs no lookup.
            try await DebugMediaFixtures.writeAudio(to: model.localRoot.appending(path: next.name), seconds: 12,
                                                    frequency: 0, tags: [])
        }

        let preferences = LyricsPreferences(defaults: defaults)
        preferences.setServer(URL(string: "https://lyric-latency.invalid")!)
        preferences.confirmEnable(preferences.snapshot)
        let search = HeldSearch()
        let provider = LRCLIBProvider(startRequest: search.start, waitBeforeFallback: {})
        let lyrics = LyricsCoordinator(preferences: preferences, provider: provider)
        let playback = PlaybackController(model: model, lyrics: lyrics)
        let player = playback.player
        player.isMuted = true
        defer {
            if playback.phase != .idle { playback.close() }
            search.release()
        }

        try #require(playback.start(ending == .skip ? [song, next] : [song], at: 0))
        try await until { search.held && playing(playback) }
        let item = try #require(player.currentItem)
        let start = player.currentTime().seconds
        try await until { player.currentTime().seconds > start + 0.2 }
        try #require(playback.current == song && playback.seekable && lyrics.state == .loading)
        #expect((item.asset as? AVURLAsset)?.url.isFileURL == true)
        #expect(playback.nowPlayingStatus.wait == nil)
        #expect(playback.nowPlayingStatus.visibleLyrics(lyrics.state) == .loading)
        try await pauseSeekResume(playback, to: 6)
        try #require(search.held && !search.cancelled && lyrics.state == .loading && player.currentItem === item)

        switch ending {
        case .noMatch:
            let before = player.currentTime().seconds
            search.release()
            try await until { lyrics.state == .unavailable && playing(playback) && player.currentTime().seconds > before + 0.2 }
            #expect(player.currentItem === item && playback.current == song)
            #expect(PlayerSection.resolve(choice: nil, available: playback.playerSections, sideways: true, lyrics: lyrics.state) == .cover)
            #expect(PlayerSection.resolve(choice: .lyrics, available: playback.playerSections, sideways: true, lyrics: lyrics.state) == .lyrics)
            try await pauseSeekResume(playback, to: 2)
            #expect(lyrics.state == .unavailable && !search.cancelled)
        case .skip:
            playback.next()
            try await until { search.cancelled && playback.current == next && playing(playback) && lyrics.state == .unavailable }
            try #require(search.held && player.currentItem !== item)
            let before = player.currentTime().seconds
            search.release()
            try await until { player.currentTime().seconds > before + 0.2 }
            #expect(playback.current == next && lyrics.state == .unavailable && playing(playback))
        case .close:
            playback.close()
            try await until { search.cancelled }
            #expect(search.held && player.currentItem == nil && player.timeControlStatus == .paused && player.rate == 0)
            search.release()
            #expect(playback.phase == .idle && !playback.isPlaying && playback.queue.isEmpty && lyrics.state == .idle)
        }
        #expect(search.paths == ["/api/get", "/api/search"])
    }

    private func playing(_ playback: PlaybackController) -> Bool {
        let player = playback.player
        return playback.phase == .ready && playback.isPlaying && !playback.isBuffering && player.currentItem?.status == .readyToPlay
            && player.timeControlStatus == .playing && player.rate > 0 && player.currentTime().seconds > 0.1
    }

    private func pauseSeekResume(_ playback: PlaybackController, to target: Double) async throws {
        let player = playback.player
        playback.togglePlayPause()
        try await until { !playback.isPlaying && player.timeControlStatus == .paused && player.rate == 0 }
        playback.seek(to: target)
        // elapsed changes optimistically. Check AVPlayer itself and the completed seek.
        try await until { playback.posterCanSample && abs(player.currentTime().seconds - target) < 0.25 }
        #expect(player.timeControlStatus == .paused && !playback.isPlaying)
        let paused = player.currentTime().seconds
        playback.togglePlayPause()
        try await until { playing(playback) && player.currentTime().seconds > paused + 0.2 }
    }

    private func until(_ ready: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(ready(), sourceLocation: sourceLocation)
    }
}
#endif
