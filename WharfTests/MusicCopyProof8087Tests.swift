import AVFoundation
import Foundation
import Testing
@testable import Wharf

@MainActor
struct MusicCopyProof8087Tests {
    @Test func coverUsesBasesAndSpeaksReadingsForBothCuesWithoutChangingCopy() throws {
        let first = "｜山《やま》 Blue Bay"
        let second = "🌕 夜（ルビ：よる）｜海《うみ》！"
        let lyrics = TrackLyrics(contents: "[00:01.00]\(first)\n[00:03.00]\(second)", source: "Fixture")
        let excerpt = try #require(LyricExcerpt(lyrics: lyrics, elapsed: 1))
        let current = CoverLyric(try #require(excerpt.current))
        let next = CoverLyric(try #require(excerpt.next))
        #expect(current.text == "山 Blue Bay")
        #expect(current.words.spoken == "やま Blue Bay")
        #expect(next.text == "🌕 夜海！")
        #expect(next.words.spoken == "🌕 よるうみ！")
        #expect(current.words.source == first && next.words.source == second)
        #expect(current.words.originalSelection(NSRange(location: 0, length: 1)) == "｜山《やま》")
        #expect(lyrics.lines.map(\.text) == [first, second])
    }

    @Test func coverLeavesLiteralTextAndOutsidePrivacyChecksAlone() throws {
        let literal = "山（やま） ｜海《unfinished"
        let line = CoverLyric(literal)
        #expect(line.text == literal && line.words.spoken == literal)
        let lyrics = TrackLyrics(contents: "[00:00]｜山《やま》 /private/fixture", source: "Fixture")
        let excerpt = try #require(LyricExcerpt(lyrics: lyrics, elapsed: 0))
        let current = CoverLyric(try #require(excerpt.current))
        #expect(current.text == "山 /private/fixture")
        #expect(LyricActivityFrame.Words(excerpt).current == nil)
    }

    #if DEBUG && targetEnvironment(simulator)
    @Test func staleConfirmationAtEndDoesNotStartAnActivityOrMislabelTimedLyrics() async throws {
        let name = UUID().uuidString
        let root = URL.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let preferences = LyricsPreferences(defaults: defaults)
        try #require(!preferences.lookUpOnline)
        let model = AppModel(isolatedRoot: root)
        let song = FileRef(location: .local, directory: "", name: name + ".m4a", size: nil)
        try await DebugMediaFixtures.writeAudio(to: model.localRoot.appending(path: song.name), seconds: 8,
                                                frequency: 220, tags: [])
        try Data("[00:00.00]Final cue".utf8).write(to: model.localRoot.appending(path: name + ".lrc"))
        let provider = LRCLIBProvider(startRequest: { _, finish in
            Issue.record("A local timed sidecar must not trigger an online lookup")
            finish(.failure(CancellationError()))
            return {}
        })
        let lyrics = LyricsCoordinator(preferences: preferences, provider: provider)
        let playback = PlaybackController(model: model, lyrics: lyrics)
        defer { playback.close() }
        playback.player.isMuted = true
        playback.liveLyrics.testOutput = { _ in Issue.record("Stale confirmation sent an activity frame") }
        try #require(playback.start([song], at: 0))
        playback.pause()
        let deadline = ContinuousClock.now + .seconds(8)
        while !playback.canShowLiveLyrics, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(playback.canShowLiveLyrics)
        let requested = playback.itemID
        let item = try #require(playback.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        try #require(playback.lyricsAtEnd && playback.itemID == requested)
        playback.startLiveLyrics(for: requested)
        #expect(playback.liveLyrics.issue == .ended)
        #expect(!playback.liveLyrics.showing)
        playback.startLiveLyrics(for: UUID())
        #expect(playback.liveLyrics.issue == .changed)
        playback.close()
        await model.mediaHistory.waitForPersistence()
    }
    #endif

    @Test func settingsGuidanceMatchesTheInclusiveAnalysisLimit() {
        #expect(HyperSyncAudio.accepts(duration: 240))
        #expect(!HyperSyncAudio.accepts(duration: 241))
        for device in ["On My iPhone", "On My iPad"] {
            let message = String(localized: LyricModelConsent.settingsGuidance(device: device))
            #expect(message == "Open a supported song up to 4 minutes long from \(device). In Now Playing → Lyrics, choose Sync Lyrics.")
        }
    }

    @Test func musicGuidanceNamesTheDeviceNotAnExternalFilesFolder() {
        let local = FileRef(location: .local, directory: "", name: "Fixture.mp3", size: nil)
        let picked = FileRef(location: .folder(UUID()), directory: "", name: local.name, size: nil)
        #expect(HistoryFile.kind(local) == .music)
        #expect(HistoryFile.kind(picked) == nil)
        for device in ["On My iPhone", "On My iPad"] {
            let message = String(localized: MusicHomeWelcome.historyGuidance(device: device))
            #expect(message == "Play a song from \(device) to see it here.")
        }
    }
}
