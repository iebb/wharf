#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import SwiftUI
import Testing
import WebKit
@testable import Wharf

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CutVerseStreamTests {
    @Test func followsLoopbackPlayerAcrossPauseAndSeeks() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Silence.m4a"
        try await DebugMediaFixtures.writeAudio(to: root.appending(path: name), seconds: 12, frequency: 0, tags: [])
        let session = try await StreamSession.open(spec: EngineSpec(kind: "local", root: root.path), path: name)
        defer { Task { await session.close() } }
        try #require(session.url.host() == "127.0.0.1" && session.url.scheme == "http")

        let source = "[00:00.00]Start\n[00:03.00]\n[00:05.00]<00:05.00>電車<00:06.00>へ<00:07.00>\n[00:08.00]End"
        let track = TrackLyrics(contents: source, source: "Lyrics file")
        var doc = CutVerseDocument(track: track, duration: .infinity, style: "Auto")
        let base = NSRange(location: 0, length: 2)
        let line = try #require(track.lines.first { $0.time == 5 })
        doc.suggestions = [line.id: [.init(source: base, base: base, reading: "でんしゃ")]]
        doc.bands = try await CutVerseBands.read(session.url)
        #expect(doc.bands == nil)

        let file = try #require(Bundle.main.url(forResource: "CutVerse", withExtension: "html"))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 850, height: 390))
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = UIWindow(windowScene: try #require(scenes.first))
        let controller = UIViewController()
        window.rootViewController = controller
        controller.view.addSubview(web)
        window.isHidden = false
        defer { window.isHidden = true }
        let coordinator = CutVerseSurface.Coordinator()
        web.navigationDelegate = coordinator
        coordinator.latest = CutVerseSurface(document: doc, time: 0, rate: 0, calm: false, failed: .constant(false))
        web.loadFileURL(file, allowingReadAccessTo: file)
        try await waitFor(web, "typeof score !== 'undefined' && score.clock === 'lyrics' && active === 0")

        // Isolate the visualizer before AVPlayer starts its own range requests and prefetch.
        let untouched = try #require(await session.stats())
        #expect((untouched.requests ?? 0) == 0)
        #expect((untouched.bytes ?? 0) == 0)

        let player = AVPlayer(url: session.url)
        player.isMuted = true
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        func pushClock() {
            let rate = player.timeControlStatus == .playing ? Double(player.rate) : 0
            coordinator.latest = CutVerseSurface(document: doc, time: player.currentTime().seconds,
                                                 rate: rate, calm: false, failed: .constant(false),
                                                 visibleLook: .constant("Auto"))
            coordinator.push(web)
        }
        player.play()
        for _ in 0..<400 {
            if player.timeControlStatus == .playing && player.currentTime().seconds > 0.15 { break }
            if player.currentItem?.status == .failed { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(player.timeControlStatus == .playing && player.currentTime().seconds > 0.15)
        pushClock()
        try await waitFor(web, "rate > 0 && current(performance.now()) > position")
        player.pause()
        pushClock()
        try await waitFor(web, "rate === 0")
        try await Task.sleep(for: .milliseconds(120))
        let frozen = try await web.evaluateJavaScript("current(performance.now())")
        let seconds = try #require(frozen as? Double)
        #expect(abs(seconds - player.currentTime().seconds) < 0.05)

        for (target, cue) in [(5.5, 1), (3.5, -1)] {
            let finished = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                                             toleranceBefore: .zero, toleranceAfter: .zero)
            try #require(finished)
            #expect(abs(player.currentTime().seconds - target) < 0.05)
            pushClock()
            try await waitFor(web, "active === \(cue) && rate === 0")
            if cue == 1 {
                let word = try await web.evaluateJavaScript("""
                    ((c) => c.text === '電車へ' && c.ruby[0].reading === 'でんしゃ' &&
                        c.words[0].t <= position && position < c.words[0].until)(score.cues[active])
                    """)
                #expect(word as? Bool == true)
                _ = try await web.evaluateJavaScript("window.beforeShuffle=score.cues;true")
                doc.visuals.look = "Ink"
                pushClock()
                try await waitFor(web, "paint.look === 'Ink' && active === 1 && score.cues === beforeShuffle")
                doc.visuals.look = "Poster"
                doc.visuals.ruby = false
                pushClock()
                try await waitFor(web, "paint.look === 'Poster' && !opts.ruby && score.cues === beforeShuffle")
                #expect(abs(player.currentTime().seconds - target) < 0.05)
            }
        }
        let played = try #require(await session.stats())
        #expect((played.requests ?? 0) > 0)
        #expect((played.bytes ?? 0) > 0)
    }

    private func waitFor(_ web: WKWebView, _ condition: String) async throws {
        for _ in 0..<200 {
            let ready = try? await web.evaluateJavaScript(condition)
            if ready as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        let final = try await web.evaluateJavaScript(condition)
        try #require(final as? Bool == true, "CutVerse timed out waiting for \(condition)")
    }
}
#endif
