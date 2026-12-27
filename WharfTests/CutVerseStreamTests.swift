#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import SwiftUI
import Testing
import WebKit
@testable import Wharf

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CutVerseStreamTests {
    @Test func enablingEnergyDuringPlaybackDoesNotReadTheStreamAgain() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Tone.m4a"
        try await DebugMediaFixtures.writeAudio(to: root.appending(path: name), seconds: 18, frequency: 440, tags: [])
        let local = await CutVerseEnergy.audioTrack(in: AVURLAsset(url: root.appending(path: name)))
        #expect(local == nil)
        let session = try await StreamSession.open(spec: EngineSpec(kind: "local", root: root.path), path: name)
        defer { Task { await session.close() } }
        let asset = AVURLAsset(url: session.url)
        let streamTrack = try #require(await CutVerseEnergy.audioTrack(in: asset))
        let item = AVPlayerItem(asset: asset)
        let meter = try #require(CutVerseEnergy(item: item, track: streamTrack))
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let second = CutVerseEnergy(item: item, track: streamTrack)
        #expect(second == nil) // Preserve an existing mix.
        player.play()
        // Let AVPlayer prefetch this small file before comparing counters.
        try await waitForPlayback(player, past: 0.6)
        let before = try #require(await session.stats())
        try #require((before.requests ?? 0) > 0 && (before.bytes ?? 0) > 0)
        #expect(meter.window(at: 0.5) == nil)
        let mix = item.audioMix
        meter.setActive(true)
        try await waitForPlayback(player, past: 2.5)
        let strong = try #require(meter.window(at: 2.25))
        // The test tone swells near 2.24s and goes quiet near 6.73s.
        let mid = (225 - Int(strong.firstTick)) * 3 + 1
        try #require(strong.levels.indices.contains(mid + 1))
        #expect(strong.levels[mid] > strong.levels[mid - 1])
        #expect(strong.levels[mid] > strong.levels[mid + 1])
        #expect(meter.window(at: 16) == nil)
        try await waitForPlayback(player, past: 7)
        let soft = try #require(meter.window(at: 6.73))
        let quiet = (673 - Int(soft.firstTick)) * 3 + 1
        try #require(soft.levels.indices.contains(quiet))
        #expect(Int(strong.levels[mid]) > 4 * Int(soft.levels[quiet]))
        let during = try #require(await session.stats())
        meter.setActive(false)
        #expect(meter.window(at: 6.73) == nil)
        try await waitForPlayback(player, past: 7.3)
        #expect(item.audioMix === mix)
        let after = try #require(await session.stats())
        #expect(before.requests == during.requests && before.requests == after.requests)
        #expect(before.bytes == during.bytes && before.bytes == after.bytes)
        // AVPlayer may probe headers and overlap ranges. There must be no
        // second transfer of the body, including while the item was created.
        let size = try #require(session.size)
        let bytes = try #require(after.bytes)
        #expect(bytes < 2 * size)
    }

    private func waitForPlayback(_ player: AVPlayer, past time: Double) async throws {
        for _ in 0..<400 {
            if player.timeControlStatus == .playing && player.currentTime().seconds > time { return }
            if player.currentItem?.status == .failed { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(player.timeControlStatus == .playing && player.currentTime().seconds > time)
    }

    @Test func followsLoopbackPlayerAcrossPauseAndSeeks() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Pulse.m4a"
        try await DebugMediaFixtures.writeAudio(to: root.appending(path: name), seconds: 12, frequency: 440, tags: [])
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

        let asset = AVURLAsset(url: session.url)
        let streamTrack = try #require(await CutVerseEnergy.audioTrack(in: asset))
        let item = AVPlayerItem(asset: asset)
        let meter = try #require(CutVerseEnergy(item: item, track: streamTrack))
        meter.setActive(true)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        func pushClock() {
            let rate = player.timeControlStatus == .playing ? Double(player.rate) : 0
            let time = player.currentTime().seconds
            coordinator.latest = CutVerseSurface(document: doc, time: time,
                                                 rate: rate, calm: false, failed: .constant(false),
                                                 visibleLook: .constant("Auto"), energy: meter.window(at: time))
            coordinator.push(web)
        }
        player.play()
        try await waitForPlayback(player, past: 0.4)
        pushClock()
        try await waitFor(web, "rate > 0 && current(performance.now()) > position && opts.level > 0.05")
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
