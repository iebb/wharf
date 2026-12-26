import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct LyricMVBeatTests {
    private func score(_ source: String) -> LyricMVScore {
        LyricMVScore(track: TrackLyrics(contents: source, source: "Fixture"))
    }

    @Test func anchorUsesPrintedBasesAndIsIndependentOfSeekOrder() {
        let source = """
        [00:01]｜小舟《こぶね》は空へ
        [00:04]東風（ルビ：こち）
        [00:07]Go GO spin!
        [00:10]鈴 鈴 音 雲
        [00:13]春（おいで）
        [00:16]青い小さな紙の船が山を越える
        [00:25]高い青空へ
        [00:28]小舟は空へ！
        [00:31]
        """
        let first = score(source)
        let replay = score(source)
        let times: [Double] = [1, 4, 7, 10, 13, 16, 25, 28]
        let expected: [LyricMVBeat] = [.hush, .wide, .rush, .steps, .call, .page, .far, .returnHit]
        for i in [7, 0, 4, 1, 3, 6, 2, 5, 0, 7] {
            #expect(first.beat(at: times[i]) == expected[i])
            #expect(replay.beat(at: times[i] + 0.1) == expected[i])
        }
        #expect(first.beat(at: 0) == .hush)
        #expect(first.beat(at: 31) == .returnHit)
        #expect(score("").beat(at: 4) == .hush)
        #expect(score("Untimed").beat(at: 4) == .hush)
    }

    @Test func tiesGapsAndReprisesUseTheSameClockAsDirections() {
        let value = score("""
        [00:00]Copper leaves spin
        [00:03]Silver wheels turn
        [00:06]Smoke above a tall kiln
        [00:09]Copper leaves spin
        [00:12]
        [00:12.60]Amber reed
        [00:15]
        [00:15.59]Lost (echo)
        [00:15.59]Copper fan
        [00:18.59]Amber reed!
        [00:19.49]
        """)
        #expect(value.beat(at: 0) == .hush)
        #expect(value.beat(at: 3) == .wide)
        #expect(value.beat(at: 6) == .far)
        #expect(value.beat(at: 9) == .hush) // Longer than 14: recall its first setting.
        #expect(value.beat(at: 12.60) == .hush)
        #expect(value.beat(at: 15.59) == .wide)
        #expect(value.direction(at: 15.59) == value.direction(for: 8))
        #expect(value.beat(at: 18.59) == .returnHit)
        #expect(score("[00:00]Round (back)").beat(at: 0) == .call)
    }

    @Test func runsBreakOnTheFourthUnlessRapid() {
        let value = score("""
        [00:00]Iron
        [00:03]Clay
        [00:06]Sand
        [00:09]Gold
        [00:12]Salt
        [00:15]Red red
        [00:18]Oak oak
        [00:21]Ash ash
        [00:24]Wax wax
        [00:27]
        """)
        let beats = (0...8).map { value.beat(at: Double($0 * 3)) }
        #expect(beats == [.hush, .wide, .wide, .wide, .far, .rush, .rush, .rush, .rush])
        let fast = score("[00:00]Amber dial\n[00:05]Wind the dial\n[00:06]Brass leaf\n[00:11]")
        #expect(fast.beat(at: 5) == .rush)
    }

    @Test func savedUnitsDistinguishStepsFromRepeatedWords() async throws {
        typealias Store = SyncedLyricsStore
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 4, sha256: Data(repeating: 9, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "beats", version: version, currentVersion: { version })
        let original = Store.Original(source: .embedded, text: "｜空《そら》空山海\n夏風夏風走れ", lines: [
            .init(sequence: 87, text: "｜空《そら》空山海", time: 0),
            .init(sequence: 2, text: "夏風夏風走れ", time: 4)
        ])
        let alignment = Store.Alignment(duration: 8, lines: [
            .init(start: 0, end: 4, words: [1, 6, 7, 8].enumerated().map { i, location in
                Store.Word(location: location, length: 1, start: Double(i), end: Double(i + 1))
            }),
            .init(start: 4, end: 8, words: (0..<3).map { i in
                Store.Word(location: 2 * i, length: 2, start: Double(4 + i), end: Double(5 + i))
            })
        ])
        let saved = try await store.synchronize(recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) { alignment }
        let track = TrackLyrics(saved: saved)
        let value = LyricMVScore(track: track)
        #expect(value.beat(at: 0) == .steps)
        #expect(value.beat(at: 4) == .rush)
        #expect(LyricMVScore(track: track.asOriginal).beat(at: 0) == .hush)
    }
}
