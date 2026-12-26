import Foundation
import Testing
import UIKit
@testable import Wharf

@Suite(.timeLimit(.minutes(1))) @MainActor
struct MVChangeTests {
    private let shortThemes = [6, 7, 13, 17, 22]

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
    /// selection separate. Give the two controls bands distinguishable inks.
    private func sample(_ track: TrackLyrics, at time: Double, theme: Int = 10, reduced: Bool = false,
                        ended: Bool = false) -> (live: KaraokeCue, frame: PosterFrame) {
        let projection = PosterIntervals(track).projection(at: time, theme: theme, reduced: reduced, ended: ended)
        let live = KaraokeCue(track, at: time, ended: ended)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
        let inks = LyricMVInks(palette: .fallback, theme: theme)
        let previous = LyricMVInks(palette: .fallback, highContrast: true, theme: theme)
        let exit = projection.change.map { PosterExit(change: $0, direction: direction, inks: previous) }
        let frame = PosterFrame.projected(track: track, live: live, at: time, direction: direction, picture: nil,
                                          inks: inks, exit: exit, quiet: projection.quiet, suggestions: [:], itemID: nil)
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
        let event = try #require(sample(track, at: 5.8).frame.exit?.change)
        #expect(event.start == 5.8 && abs(event.duration - 0.30) < 1e-10)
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
            #expect(frame.band == (time < half ? exit.inks : frame.inks))
            #expect(stage.band?.time == (time < half ? 6.1 : 9.1))
        }
        #expect(event.fraction(at: 6.1) == 1)
        #expect(onset.frame.exit == nil && onset.frame.stage(for: onset.live).selected)
        let hit = try #require(onset.frame.cue.pop)
        #expect(hit.id.lineID == 4 && hit.text.source == "Flicker," && hit.elapsed == 0)
        #expect(hit.range == NSRange(location: 0, length: 8) && hit.start == 6.1 && hit.end == 6.56)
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

    @Test func savedGapsAloneBoundChangesEvenOnFastRepeatedLines() async throws {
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
        for theme in 1...24 {
            for reduced in [false, true] {
                func change(_ time: Double) -> PosterChange? {
                    intervals.change(at: time, theme: theme, reduced: reduced)
                }
                func marker(_ time: Double) -> Int {
                    intervals.marker(at: time, theme: theme, reduced: reduced)
                }
                // No intro, no change during a word, a 159 ms gap, or a direct join.
                for time in [0.99, 1, 1.5, 2, 4, 4.0625, 4.41, 4.51, 4.669.nextDown, 4.669, 4.769.nextDown, 4.769] {
                    #expect(change(time) == nil)
                }
                if theme == 1 || (theme == 15 && !reduced) {
                    #expect(change(4.0.nextDown) == nil && change(4.41.nextDown) == nil)
                    continue
                }
                let limit = reduced ? 0.20 : (shortThemes.contains(theme) ? 0.30 : 0.42)
                for (start, end) in [(4 - limit, 4.0), (4.25, 4.41)] {
                    let event = try #require(change(start), "Theme \(theme), reduced \(reduced)")
                    #expect(event.start == start && event.duration == end - start)
                    #expect(change(start.nextDown) == nil && event.fraction(at: start) == 0)
                    #expect(abs(event.fraction(at: start + event.duration / 4) - 0.25) < 1e-10)
                    let half = start + event.duration / 2
                    #expect(marker(start.nextDown) != marker(start) && marker(half.nextDown) != marker(half))
                    #expect(change(end.nextDown) == event && change(end) == nil && event.fraction(at: end) == 1)
                    #expect(marker(end.nextDown) != marker(end))
                }
            }
        }
        // The first line's timing outlasts its final word. The second line's
        // first attack is delayed; neither offset moves the actual onset.
        let (live, rest) = sample(track, at: 2)
        #expect(live.current != nil && rest.cue.isQuiet && !rest.stage(for: live).selected)
        #expect(sample(track, at: 2.3).frame.cue.quietPage == rest.cue.quietPage)
        #expect(sample(track, at: 4.0625.nextDown).frame.cue.pop == nil)
        #expect(sample(track, at: 4.0625).frame.cue.pop?.elapsed == 0)
        for start in starts.dropFirst(2) {
            let frame = sample(track, at: start).frame
            #expect(frame.exit == nil && frame.cue.pop?.range == NSRange(location: 0, length: 3))
        }
        #expect(PosterIntervals(track.asOriginal).change(at: 3.9, theme: 10, reduced: false) == nil)
    }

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
