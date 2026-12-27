import Foundation
import Testing
import UIKit
@testable import Wharf

@Suite(.timeLimit(.minutes(1))) @MainActor
struct MVChangeTests {
    private typealias Store = SyncedLyricsStore

    private func aligned(_ rows: [Store.Line], _ timings: [Store.LineTiming?]) async throws -> TrackLyrics {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 1, sha256: Data(repeating: 5, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "changes", version: version, currentVersion: { version })
        let original = Store.Original(source: .embedded, text: rows.map(\.text).joined(separator: "\n"), lines: rows)
        let alignment = Store.Alignment(duration: 20, lines: timings)
        let saved = try await store.synchronize(recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) { alignment }
        return TrackLyrics(saved: saved)
    }

    /// Use the same projection as the painted stage, leaving Karaoke's live
    /// selection separate. Give the outgoing layer distinct ink so any
    /// midpoint swap in the control band is detectable.
    private func sample(_ track: TrackLyrics, at time: Double, theme: Int = 10, reduced: Bool = false,
                        ended: Bool = false, rate: Double = 1) -> (live: KaraokeCue, frame: PosterFrame) {
        let intervals = PosterIntervals(track)
        let projection = intervals.projection(at: time, theme: theme, reduced: reduced, ended: ended, rate: rate)
        let live = KaraokeCue(track, at: time, ended: ended)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
        let inks = LyricMVInks(palette: .fallback, theme: theme)
        let previous = LyricMVInks(palette: .fallback, highContrast: true, theme: theme)
        // Match KaraokeView: neither accessibility setting needs an outgoing layer.
        let exit = reduced ? nil : projection.change.map { PosterExit(change: $0, direction: direction, inks: previous) }
        var frame = PosterFrame.projected(track: track, live: live, at: time, direction: direction, picture: nil,
                                          inks: inks, exit: exit, quiet: projection.quiet, suggestions: [:], itemID: nil)
        frame.rate = rate
        frame.intervals = intervals
        frame.dense = intervals.still(lineID: projection.quiet?.current.id ?? live.current?.id, rate: rate)
        return (live, frame)
    }

    @Test func lineOnlyCutsOnTheBeatAndHoldsThroughBlanksUntilEOF() throws {
        let track = TrackLyrics(contents: """
        [00:00]
        [00:01]Copper
        [00:02]
        [00:04]Superseded
        [00:04]Tin cup
        [00:04.250]
        [00:06]Copper
        [00:06.080]Tin cup
        [00:07]
        """, source: "Fixture")
        let intervals = PosterIntervals(track)
        for theme in 1...24 {
            for reduced in [false, true] {
                for time in [Double.nan, .infinity, -1, 0, 1, 2, 3.875, 4.0.nextDown, 4, 4.125, 4.25, 5.999, 6, 6.08] {
                    #expect(intervals.change(at: time, theme: theme, reduced: reduced) == nil)
                }
                let onset = sample(track, at: 4, theme: theme, reduced: reduced)
                let hit = try #require(onset.frame.cue.pop)
                #expect(hit.range == nil && hit.text.source == "Tin cup" && hit.start == 4)
                #expect(onset.frame.stage(for: onset.live).selected)
            }
        }
        let intro = sample(track, at: 0.5)
        #expect(intro.frame.cue.current == nil && intro.frame.cue.next?.source == "Copper")
        for time in [4.25, 5.999, 4.25] {
            let (live, frame) = sample(track, at: time)
            #expect(live.current == nil && live.next?.time == 6)
            #expect(frame.cue.current?.source == "Tin cup" && frame.cue.next?.source == "Copper")
            #expect(frame.cue.isQuiet && frame.cue.pop == nil)
            let stage = frame.stage(for: live)
            #expect(stage.line?.time == 4 && stage.band?.time == 6 && !stage.selected)
        }
        let (gap, last) = sample(track, at: 10)
        #expect(gap.current == nil && last.cue.pop == nil && last.cue.next == nil)
        #expect(last.stage(for: gap).line?.time == 6.08 && !last.stage(for: gap).selected)
        let (live, eof) = sample(track, at: 10, ended: true)
        #expect(eof.stage(for: live).line == nil && eof.cue.current == nil && eof.cue.next == nil)
        let empty = PosterIntervals().projection(at: 10, theme: 2, reduced: false)
        #expect(empty.quiet == nil && empty.change == nil)
    }

    @Test func lanternHoldsThenRevealsTheWholeFirstWordAtItsSavedOnset() async throws {
        let track = try await aligned([
            .init(sequence: 9, text: "Past the last jetty", time: 3.2),
            .init(sequence: 4, text: "Flicker, flicker, shine!", time: 6.1),
            .init(sequence: 7, text: "Red thread through the harbour", time: 9.1)
        ], [
            .init(start: 3.2, end: 5.8, words: [
                .init(location: 0, length: 4, start: 3.2, end: 3.8),
                .init(location: 5, length: 3, start: 3.8, end: 4.1),
                .init(location: 9, length: 4, start: 4.1, end: 4.72),
                .init(location: 14, length: 5, start: 4.72, end: 5.8)
            ]),
            .init(start: 6.1, end: 8.85, words: [
                .init(location: 0, length: 8, start: 6.1, end: 6.56),
                .init(location: 9, length: 8, start: 6.56, end: 7.23),
                .init(location: 18, length: 6, start: 7.23, end: 8.85)
            ]),
            .init(start: 9.1, end: 12.6, words: [
                .init(location: 0, length: 3, start: 9.1, end: 9.7),
                .init(location: 4, length: 6, start: 9.7, end: 10.55),
                .init(location: 11, length: 7, start: 10.55, end: 11.02),
                .init(location: 19, length: 3, start: 11.02, end: 11.32),
                .init(location: 23, length: 7, start: 11.32, end: 12.6)
            ])
        ])
        let old = sample(track, at: 5.8.nextDown).frame
        #expect(old.exit == nil && old.cue.pop?.text.source == "jetty")
        // The same saved gap is 240 ms at 1.25×. Hold both seek targets
        // right up to the cue rather than rushing a move through that gap.
        let start = 5.8
        for time in [start, 5.95, 6.1.nextDown] {
            let (live, held) = sample(track, at: time, rate: 1.25)
            #expect(live.current == nil && live.highlight == nil && held.exit == nil)
            #expect(held.cue.isQuiet && held.cue.pop == nil && held.cue.spans == old.cue.spans)
            #expect(held.cue.current?.source == "Past the last jetty" && held.cue.spans.last?.end == 5.8)
            let actions = held.stage(for: live)
            #expect(actions.line?.id == 9 && actions.band?.id == 4 && !actions.selected)
        }
        let event = try #require(sample(track, at: start).frame.exit?.change)
        #expect(event.start == start && abs(event.duration - 0.30) < 1e-10 && event.end == 6.1)
        #expect(event.fraction(at: start) == 0 && event.eased(at: start) == 0)
        let half = event.start + event.duration / 2
        let onset = sample(track, at: 6.1)
        for time in [event.start, half.nextDown, half, 6.1.nextDown, 5.93] {
            let (live, frame) = sample(track, at: time)
            #expect(frame.time == time && live.current == nil && live.highlight == nil)
            #expect(live.next?.id == 4 && live.anchor?.time == 6.1)
            let exit = try #require(frame.exit)
            #expect(exit.change == event && exit.cue?.current?.source == "Past the last jetty")
            #expect(exit.cue?.isQuiet == true && exit.cue?.pop == nil && exit.cue?.spans == old.cue.spans)
            #expect(frame.cue.isQuiet && frame.cue.pop == nil && frame.cue.spans == onset.frame.cue.spans)
            #expect(frame.cue.current?.source == "Flicker, flicker, shine!" && frame.cue.next?.source == track.lines[2].text)
            let stage = frame.stage(for: live)
            #expect(!stage.selected && stage.line?.time == 6.1)
            #expect(frame.holdsBand == (time < half))
            #expect(frame.band == frame.inks)
            #expect(stage.band == nil)
        }
        #expect(event.fraction(at: 6.1) == 1)
        #expect(onset.frame.exit == nil && onset.frame.stage(for: onset.live).selected)
        #expect(onset.frame.stage(for: onset.live).band?.time == 9.1)
        let hit = try #require(onset.frame.cue.pop)
        #expect(hit.id.lineID == 4 && hit.text.source == "Flicker," && hit.elapsed == 0)
        #expect(hit.range == NSRange(location: 0, length: 8) && hit.start == 6.1 && hit.end == 6.56)
        for rate in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0] {
            let (live, frame) = sample(track, at: 6.1, rate: rate)
            #expect(frame.exit == nil && frame.cue.pop?.id == hit.id && frame.cue.pop?.elapsed == 0)
            #expect(frame.stage(for: live).selected && live.highlight?.sequence == 4)
        }
        #expect(sample(track, at: 6.56.nextDown).frame.cue.pop?.id == hit.id)
        #expect(sample(track, at: 6.56).frame.cue.pop?.range == NSRange(location: 9, length: 8))
        #expect(sample(track, at: 6.1).frame.cue.pop?.id == hit.id)
        for theme in 1...24 {
            let (live, tail) = sample(track, at: 12.6, theme: theme)
            #expect(live.current == nil && !tail.stage(for: live).selected && tail.stage(for: live).line?.time == 9.1)
            #expect(tail.cue.isQuiet && tail.cue.pop == nil && tail.cue.next == nil && tail.cue.spans.count == 5)
        }
        let eof = sample(track, at: 20, ended: true).frame
        #expect(eof.exit == nil && eof.cue.current == nil && !eof.cue.isQuiet)
        let back = sample(track, at: 3.2.nextDown).frame
        #expect(back.cue.current == nil && back.cue.next?.source == "Past the last jetty")
        #expect(sample(track, at: 5.93).frame.exit?.change == event)
    }

    @Test func sparseApproachToFastRepeatedLinesDoesNotSlideEvenAcrossALongGap() async throws {
        let starts = [1.0, 4.0, 4.41, 4.669, 4.769]
        let ends = [2.0, 4.25, 4.51, 4.769, 4.9]
        let rows = starts.indices.map { Store.Line(sequence: 90 - $0, text: "Tin cup", time: starts[$0]) }
        let timing: [Store.LineTiming?] = starts.indices.map { i in
            let attack = starts[i] + (i == 1 ? 0.0625 : 0)
            return Store.LineTiming(start: starts[i], end: i == 0 ? 2.3 : ends[i], words: [
                .init(location: 0, length: 3, start: attack, end: attack + 0.03125),
                .init(location: 4, length: 3, start: ends[i] - 0.05, end: ends[i])
            ])
        }
        let track = try await aligned(rows, timing)
        let intervals = PosterIntervals(track)
        // Independent rolling window in real seconds. Count across rows,
        // including those BEFORE the fifth onset, without rounding to ticks.
        for rate in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0] {
            var words: [(row: Int, time: Double)] = []
            for i in timing.indices {
                let line = try #require(timing[i])
                for word in line.words { words.append((i, word.start / rate)) }
            }
            var dense = Set<Int>()
            for first in words {
                let window = words.filter { $0.time >= first.time && $0.time <= first.time + 1 }
                if window.count >= 5 { dense.formUnion(window.map { $0.row }) }
            }
            for i in starts.indices {
                let id = track.lines[i].id
                #expect(intervals.dense(lineID: id, rate: rate) == dense.contains(i))
                #expect(intervals.rapid(lineID: id, rate: rate) == (i != 0))
            }
        }
        for theme in 1...24 {
            for reduced in [false, true] {
                func marker(_ time: Double) -> Int {
                    intervals.marker(at: time, theme: theme, reduced: reduced)
                }
                // No intro, long-gap slide into the burst, 160 or 159 ms
                // transition, or motion over a direct join.
                for time in [0.99, 1, 1.5, 2, 2.25, 3.8, 4.0.nextDown, 4, 4.0625, 4.25, 4.33, 4.41.nextDown,
                             4.41, 4.51, 4.669.nextDown, 4.669, 4.769.nextDown, 4.769] {
                    #expect(intervals.change(at: time, theme: theme, reduced: reduced) == nil)
                }
                #expect(marker(2.3) == marker(4.0.nextDown))
                for edge in starts + ends + [4.0625] { #expect(marker(edge.nextDown) != marker(edge)) }
            }
        }
        // The first line's timing outlasts its final word. The second line's
        // first attack is delayed; neither offset moves the actual onset.
        let (live, rest) = sample(track, at: 2)
        #expect(live.current != nil && rest.cue.isQuiet && !rest.stage(for: live).selected)
        #expect(rest.stage(for: live).line?.id == 90 && rest.stage(for: live).band?.id == 89)
        #expect(sample(track, at: 2.3).frame.cue.quietPage == rest.cue.quietPage)
        #expect(sample(track, at: 4.0.nextDown).frame.cue.quietPage == rest.cue.quietPage)
        #expect(sample(track, at: 4.0625.nextDown).frame.cue.pop == nil)
        #expect(sample(track, at: 4.0625).frame.cue.pop?.elapsed == 0)
        for i in starts.indices.dropFirst(2) {
            let (live, frame) = sample(track, at: starts[i])
            #expect(frame.exit == nil && frame.cue.pop?.range == NSRange(location: 0, length: 3))
            #expect(frame.cue.pop?.elapsed == 0 && frame.cue.pop?.id.lineID == 90 - i)
            #expect(frame.stage(for: live).selected && frame.stage(for: live).line?.id == 90 - i)
        }
        #expect(PosterIntervals(track.asOriginal).change(at: 3.9, theme: 10, reduced: false) == nil)
    }

    @Test(arguments: [12, 23]) func incomingDensityProtectsTheFirstOnsetBeforeTheLineBreak(_ theme: Int) throws {
        // The five starts span exactly [3.50, 4.50] in track time. Neither
        // row alone is dense; both starts are well clear of the no-slide rule.
        let track = TrackLyrics(contents: """
        [00:01]<00:01>West <00:03.50>go <00:03.55>to<00:03.60>
        [00:04]<00:04>North <00:04.20>Gate <00:04.50>Open<00:05>
        """, source: "Fixture")
        let map = PosterIntervals(track)
        let measure = PosterPairMeasure()
        for rate in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0] {
            let dense = (4.50 - 3.50) / rate <= 1
            for line in track.lines {
                #expect(!map.rapid(lineID: line.id, rate: rate))
                #expect(map.dense(lineID: line.id, rate: rate) == dense)
            }
            let (live, frame) = sample(track, at: 1, theme: theme, rate: rate)
            let page = try #require(measure.compose(frame, live: live, track: track, size: CGSize(width: 354, height: 480),
                                                    panes: nil, viewport: CGSize(width: 402, height: 874), bleed: 24, scale: 1))
            #expect(page.layout.nextCount == 3)
            let deadline = 4.0 - 0.30 * rate
            if dense {
                #expect(page.arrival == nil && map.change(at: 3.6, theme: theme, reduced: false, rate: rate) == nil)
            } else {
                let preview = try #require(page.arrival)
                let handoff = map.projection(at: 3.6, theme: theme, reduced: false, rate: rate)
                #expect(preview.end <= min(deadline, 3.6) && preview.opacity(2, at: deadline) == 1)
                if theme == 23 {
                    #expect(handoff.change == nil && handoff.quiet?.current.time == 4)
                } else {
                    let move = try #require(handoff.change)
                    #expect(move.start == 3.60 && move.end <= 4 && move.duration / rate <= 0.55)
                }
            }
            let first = sample(track, at: 3.5, theme: theme, rate: rate).frame
            #expect(first.dense == dense && first.cue.pop?.text.source == "go" && first.cue.pop?.elapsed == 0)
            let north = sample(track, at: 4, theme: theme, rate: rate).frame
            #expect(north.dense == dense && north.cue.pop?.text.source == "North" && north.cue.pop?.elapsed == 0)
        }
    }

    @Test func projectedPairKeepsTheExactOccurrenceAcrossTheRestAndBackwardSeek() async throws {
        let track = try await aligned([
            .init(sequence: 19, text: "Blue Blue playing", time: 3.3),
            .init(sequence: 5, text: "阿弥陀籤", time: 5.45),
            .init(sequence: 7, text: "Wait for light", time: 6.64)
        ], [
            .init(start: 3.3, end: 4.3, words: [
                .init(location: 0, length: 4, start: 3.3, end: 3.44),
                .init(location: 5, length: 4, start: 3.49, end: 3.65),
                .init(location: 10, length: 7, start: 3.7, end: 4.3)
            ]),
            .init(start: 5.45, end: 6.35, words: [.init(location: 0, length: 4, start: 5.45, end: 6.35)]),
            .init(start: 6.64, end: 7.9, words: [
                .init(location: 0, length: 4, start: 6.64, end: 7.03),
                .init(location: 5, length: 3, start: 7.12, end: 7.31),
                .init(location: 9, length: 5, start: 7.33, end: 7.9)
            ])
        ])
        for theme in 1...24 {
            let fast = sample(track, at: 3.55, theme: theme)
            #expect(fast.frame.cue.pop?.range == NSRange(location: 5, length: 4))
            #expect(sample(track, at: 3.47, theme: theme).frame.cue.pop == nil)
            let before = sample(track, at: 5.24, theme: theme)
            #expect(before.frame.cue.current?.source == "Blue Blue playing" && before.frame.cue.pop == nil)
            #expect(before.frame.cue.next?.source == "阿弥陀籤" && before.frame.exit == nil)
            // The following 1.19 s interval protects even the transition
            // into this line. The long rest does not override that veto.
            for time in [4.3, 4.55, 5.25, 5.35, 5.45.nextDown, 5.45, 5.35] {
                let (live, frame) = sample(track, at: time, theme: theme)
                let targets = frame.stage(for: live)
                #expect(frame.exit == nil)
                if time < 5.45 {
                    #expect(targets.line?.id == 19 && targets.band?.id == 5 && !targets.selected)
                    #expect(frame.cue.spans == fast.frame.cue.spans && frame.cue.next?.source == "阿弥陀籤")
                    #expect(frame.cue.pop == nil && live.highlight == nil)
                } else {
                    #expect(targets.line?.id == 5 && frame.cue.current?.source == "阿弥陀籤")
                    #expect(frame.cue.spans.count == 1 && frame.cue.spans.first?.start == 5.45)
                    #expect(frame.cue.pop?.start == 5.45 && frame.cue.pop?.elapsed == 0)
                    #expect(targets.selected && targets.band?.id == 7)
                }
            }
            // Half speed gives both neighbours room. The exact same saved
            // occurrence moves once and remains unlit until the original cue.
            let settled = 4.3 + 0.55 * 0.5
            for time in [4.3, settled.nextDown, settled, 5.45.nextDown, 4.4] {
                let (live, frame) = sample(track, at: time, theme: theme, rate: 0.5)
                let targets = frame.stage(for: live)
                #expect(targets.line?.id == 5 && !targets.selected && frame.cue.pop == nil)
                #expect(frame.cue.current?.source == "阿弥陀籤" && frame.cue.spans.first?.start == 5.45)
                if theme != 23 && time < settled {
                    #expect(frame.exit?.change.start == 4.3 && frame.exit?.change.end == settled)
                    #expect(targets.band == nil)
                } else {
                    #expect(frame.exit == nil && targets.band?.id == 7)
                }
            }
        }
    }

    @Test func everyPosterStyleSwitchesActionsWithTheVisibleWords() {
        let track = TrackLyrics(contents: """
        [00:01]<00:01>Echo<00:02.84>
        [00:03]<00:03>Echo<00:04>
        [00:05]<00:05>After<00:06>
        [00:07]<00:07>Later<00:08>
        """, source: "Fixture")
        let intervals = PosterIntervals(track)
        #expect(!PosterIntervals.usesNewStage(0))
        #expect(!PosterIntervals.usesNewStage(25))
        for theme in 1...24 {
            #expect(PosterIntervals.usesNewStage(theme))
            for reduced in [false, true] {
                let before = sample(track, at: 2.84.nextDown, theme: theme, reduced: reduced)
                #expect(before.frame.exit == nil && before.frame.cue.pop?.id.lineID == 0)
                let onset = sample(track, at: 3, theme: theme, reduced: reduced)
                #expect(onset.frame.exit == nil && onset.frame.cue.pop?.id.lineID == 1)
                #expect(onset.frame.stage(for: onset.live).band?.id == 2)
                // Too little room: identical words, distinct original seek targets.
                for time in [2.84, 2.92, 3.0.nextDown, 2.85] {
                    let (live, frame) = sample(track, at: time, theme: theme, reduced: reduced)
                    let actions = frame.stage(for: live)
                    #expect(frame.cue.isQuiet && frame.cue.pop == nil && live.highlight == nil)
                    #expect(frame.cue.spans == before.frame.cue.spans && frame.cue.next?.source == "Echo")
                    #expect(actions.line?.id == 0 && actions.band?.id == 1 && !actions.selected)
                    #expect(frame.exit == nil && !frame.holdsBand && frame.band == frame.inks)
                }
                // The second rest has room. The following action appears
                // exactly once, immediately in still mode, otherwise at settle.
                func marker(_ time: Double) -> Int {
                    intervals.marker(at: time, theme: theme, reduced: reduced)
                }
                #expect(marker(4.0.nextDown) != marker(4))
                #expect(marker(4) == marker(4.275) && marker(4.275) == marker(4.55.nextDown))
                #expect((marker(4.55.nextDown) == marker(4.55)) == (reduced || theme == 23))
                #expect(marker(5.0.nextDown) != marker(5))
                for time in [4, 4.275, 4.55.nextDown, 4.55, 5.0.nextDown, 4.1] {
                    let (live, frame) = sample(track, at: time, theme: theme, reduced: reduced)
                    let actions = frame.stage(for: live)
                    #expect(frame.cue.isQuiet && frame.cue.pop == nil && live.highlight == nil)
                    #expect(frame.cue.current?.source == "After" && frame.cue.next?.source == "Later")
                    #expect(actions.line?.id == 2 && !actions.selected && frame.band == frame.inks)
                    if reduced || theme == 23 || time >= 4.55 {
                        #expect(frame.exit == nil && !frame.holdsBand && actions.band?.id == 3)
                    } else {
                        #expect(frame.exit?.change.start == 4 && frame.exit?.cue?.pop == nil)
                        #expect(actions.band == nil)
                    }
                }
            }
        }
    }

    // Legacy MVChange compositor only. Its clip and seam tests do not
    // describe Poster Pop, which uses the measured pair and never calls it.
    private typealias Pixel = SIMD4<UInt8>
    private let red = Pixel(255, 0, 0, 255)
    private let blue = Pixel(0, 0, 255, 255)

    /// RGB separates the outgoing page, incoming ground and incoming page. The old ground is black.
    private func paint(_ theme: Int, at fraction: CGFloat, reduced: Bool = false,
                       japanese: Bool = false, mirrored: Bool = false) throws -> [Pixel] {
        let width = 72, height = 48
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        let bounds = canvas.insetBy(dx: 4, dy: 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        var pixels = [Pixel](repeating: .zero, count: width * height)
        try pixels.withUnsafeMutableBytes { buffer in
            let cg = try #require(CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: format))
            cg.translateBy(x: 0, y: CGFloat(height))
            cg.scaleBy(x: 1, y: -1)
            let transform = cg.ctm, clip = cg.boundingBoxOfClipPath
            cg.setFillColor(UIColor.green.cgColor)
            cg.fill(bounds) // Hill can expose the incoming ground at the corners.
            MVChange.paint(in: cg, bounds: bounds, theme: theme, japanese: japanese, mirrored: mirrored,
                           reduced: reduced, fraction: fraction, oldGround: .black, newGround: .green) {
                cg.setFillColor(UIColor.red.cgColor)
                cg.fill(canvas) // Deliberately oversized to check containment.
            } current: {
                cg.setFillColor(UIColor.blue.cgColor)
                cg.fill(canvas)
            }
            #expect(cg.ctm == transform && cg.boundingBoxOfClipPath == clip)
        }
        var page = [Pixel]()
        var escaped = false
        for (i, pixel) in pixels.enumerated() {
            if (4..<(width - 4)).contains(i % width), (4..<(height - 4)).contains(i / width) {
                page.append(pixel)
            } else if pixel != .zero { escaped = true }
        }
        #expect(!escaped, "Theme \(theme) escaped the stage at \(fraction)")
        return page
    }

    @Test func pageBoundariesAreOpaqueClippedAndDirectional() throws {
        for theme in 2...24 {
            for reduced in [false, true] {
                let first = try paint(theme, at: 0, reduced: reduced)
                let last = try paint(theme, at: 1, reduced: reduced)
                #expect(first.allSatisfy { $0 == red })
                #expect(last.allSatisfy { $0 == blue })
            }
            if theme == 8 || theme == 21 { continue }
            let middle = try paint(theme, at: 0.5)
            if theme == 15 {
                #expect(middle.allSatisfy { $0 == blue })
            } else {
                #expect(middle.contains(red) && middle.contains(blue), "Theme \(theme) did not reveal both pages")
            }
        }
        for theme in [5, 6, 13, 17, 22] {
            let shifted = try paint(theme, at: 0.37)
            #expect(shifted.allSatisfy { $0 == red || $0 == blue }, "Seam in theme \(theme)")
        }
        #expect(try paint(5, at: 0.5).first == red)
        #expect(try paint(5, at: 0.5, japanese: true).first == blue)
        #expect(try paint(19, at: 0.5).first == red)
        #expect(try paint(19, at: 0.5, mirrored: true).first == blue)
    }

    @Test func twoStageFadeBlendsGroundsWithoutSuperimposingWords() throws {
        // At a quarter, half of the old page remains and 5/32 of the new ground shows.
        // The midpoint is only the two grounds. The second half reverses the page roles.
        let samples: [(CGFloat, Pixel)] = [(0.25, Pixel(128, 40, 0, 255)),
                                          (0.50, Pixel(0, 128, 0, 255)),
                                          (0.75, Pixel(0, 88, 128, 255))]
        for theme in 2...24 {
            for reduced in [false, true] where reduced || theme == 8 || theme == 21 {
                for (fraction, expected) in samples {
                    let page = try paint(theme, at: fraction, reduced: reduced)
                    let color = try #require(page.first)
                    #expect(page.allSatisfy { $0 == color })
                    let close = (0..<3).allSatisfy { abs(Int(color[$0]) - Int(expected[$0])) <= 2 }
                    #expect(close && color.w == 255, "Theme \(theme), \(fraction): \(color) vs \(expected)")
                }
            }
        }
    }
}
