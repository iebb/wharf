import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct LyricMVDirectionTests {
    @Test func twoDifferentSequencesHoldRunsAndRecallTheirOwnPhrases() {
        let whirligig = TrackLyrics(contents: """
        [00:00]｜銅葉《どうよう》の影をひろう
        [00:05]空箱に風の色をためる
        [00:10]くるりころり鉤を回す
        [00:11.40]桟橋から小箱を放る
        [00:13.20]ぽとり
        [00:14.50]
        [00:16.50]銅葉の影をひろう！
        [00:19]
        """, source: "Fixture")
        let bellows = TrackLyrics(contents: """
        [00:00]Twist the twin tin dials
        [00:01.50]Wind through the copper coil
        [00:03]Violet valves
        [00:07]Round the attic seam
        [00:11]VIOLET   VALVES!
        [00:13]Tic
        [00:14]
        """, source: "Fixture")
        let first = LyricMVScore(track: whirligig)
        let second = LyricMVScore(track: bellows)
        let firstScenes = [0, 1, 2, 3, 4, 6].map { first.direction(for: $0).scene }
        let secondScenes = (0...5).map { second.direction(for: $0).scene }
        #expect(firstScenes == [.quiet, .quiet, .rush, .rush, .breath, .returnHit])
        #expect(secondScenes == [.rush, .rush, .quiet, .quiet, .returnHit, .breath])
        #expect(first.direction(for: 0).mirrored != first.direction(for: 6).mirrored)
        #expect(second.direction(for: 2).mirrored != second.direction(for: 4).mirrored)
        #expect(first.direction(for: 2).entryMotion)
        #expect(!first.direction(for: 3).entryMotion)
        #expect(!first.direction(for: 4).entryMotion)
        #expect(first.direction(for: 6).entryMotion)

        let replay = LyricMVScore(track: whirligig)
        for id in [6, 2, 0, 3, 6, 4, 2] {
            #expect(replay.direction(for: id) == first.direction(for: id))
        }
    }

    @Test func sameOpeningChangesAgainstTheRestOfTheRecord() {
        func opening(_ third: String, _ fourth: String, _ end: String) -> LyricMVScene {
            let track = TrackLyrics(contents: """
            [00:00]Amber dial
            [00:02]Brass loops
            [00:\(third)]Coral rolls
            [00:\(fourth)]Cedar rotor
            [00:\(end)]
            """, source: "Fixture")
            return LyricMVScore(track: track).direction(for: 0).scene
        }
        #expect(opening("08", "14", "20") == .rush)
        #expect(opening("03", "04", "05") == .quiet)
    }

    @Test func rushCanOccupyMostOfTheSequenceWithoutSwallowingAShortRest() {
        let track = TrackLyrics(contents: """
        [00:00]Porcelain vane
        [00:05]Whip the wire on the wheel
        [00:06.50]Bind the drum on the bar
        [00:08]Clamp the gauge around the pipe
        [00:09.50]Thread the brass into the spool
        [00:10.40]Op
        [00:11.10]
        [00:13.50]Lacquer hull
        [00:18.50]
        """, source: "Fixture")
        let score = LyricMVScore(track: track)
        let scenes = [0, 1, 2, 3, 4, 5, 7].map { score.direction(for: $0).scene }
        #expect(scenes == [.quiet, .rush, .rush, .rush, .rush, .breath, .quiet])
        #expect(!score.direction(for: 5).entryMotion)
    }

    @Test func tiesEchoesAndBlankMarkersFollowTheReader() {
        let track = TrackLyrics(contents: """
        [00:00]Dart
        [00:00]Thistle engines
        [00:04][00:05][00:06]Dart
        [00:07]Thistle engines
        [00:07]
        [00:09]DART
        """, source: "Fixture")
        let score = LyricMVScore(track: track)
        #expect(track.activeLine(at: 0)?.id == 1)
        #expect(track.activeLine(at: 7)?.id == 6)
        let still = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false)
        for id in [0, 5, 6, -1] { #expect(score.direction(for: id) == still) }
        for id in 2...4 {
            let echo = score.direction(for: id)
            #expect(echo.scene == .rush && !echo.mirrored)
            #expect(echo.entryMotion == (id == 2))
        }
        let reprise = score.direction(for: 7)
        #expect(reprise.scene == .returnHit && reprise.mirrored && reprise.entryMotion)
        let plain = TrackLyrics(contents: "Clay rudder", source: "Fixture")
        #expect(LyricMVScore(track: plain).direction(for: 0) == still)
    }

    @Test func longRepriseKeepsItsSilhouetteAndNearbyReturnGetsTheOnlyEntrance() {
        let track = TrackLyrics(contents: """
        [00:00]A little kiln in a blue cart
        [00:05]Mica
        [00:08]Crank the cog and flip the flint
        [00:09.50]A little kiln in a blue cart
        [00:12]Mica
        [00:14]
        """, source: "Fixture")
        let score = LyricMVScore(track: track)
        #expect(score.direction(for: 0).scene == .quiet)
        #expect(score.direction(for: 2).scene == .rush)
        #expect(!score.direction(for: 2).entryMotion)
        #expect(score.direction(for: 3).scene == .quiet && score.direction(for: 3).mirrored)
        #expect(score.direction(for: 4).scene == .returnHit && score.direction(for: 4).entryMotion)
    }

    @Test func actualWordSpacingMattersEvenWithEqualLineWindows() async throws {
        typealias Store = SyncedLyricsStore
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 4, sha256: Data(repeating: 9, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "tiles", version: version, currentVersion: { version })
        let original = Store.Original(source: .embedded, text: "砂庭紙鳥\n灯貝水梢\n霞舟霜笛", lines: [
            .init(sequence: 91, text: "砂庭紙鳥", time: 0),
            .init(sequence: 4, text: "灯貝水梢", time: 4),
            .init(sequence: 38, text: "霞舟霜笛", time: 8)
        ])
        func phrase(_ start: Double, step: Double) -> Store.LineTiming {
            let words = (0..<4).map { i in
                Store.Word(location: i, length: 1, start: start + Double(i) * step,
                           end: start + Double(i + 1) * step)
            }
            return .init(start: start, end: start + 3, words: words)
        }
        let alignment = Store.Alignment(duration: 12, lines: [
            phrase(0, step: 0.75), phrase(4, step: 0.14), phrase(8, step: 0.75)
        ])
        let saved = try await store.synchronize(recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) { alignment }
        let track = TrackLyrics(saved: saved)
        let score = LyricMVScore(track: track)
        #expect(score.direction(for: 91).scene == .quiet)
        #expect(score.direction(for: 4).scene == .rush)
        #expect(score.direction(for: 38).scene == .quiet)
        #expect(LyricMVScore(track: track.asOriginal).direction(for: 4).scene == .quiet)
        let disabled = try await store.setUseSyncedTiming(false, for: recording, matching: original)
        #expect(LyricMVScore(track: TrackLyrics(saved: disabled)).direction(for: 4).scene == .quiet)
    }
}
