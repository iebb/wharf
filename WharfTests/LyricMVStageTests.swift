import SwiftUI
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct LyricMVStageTests {
    @Test func fiveWordLimitUsesOneRealSecondAcrossALineBreak() throws {
        // Five onsets, not five adjacent intervals. No individual line
        // contains five words, and the earlier line is intentionally sparse.
        let track = TrackLyrics(contents: """
        [00:00.00]<00:00.00>Long<00:00.50>
        [00:03.00]<00:03.00>One<00:03.30> <00:03.40>two<00:03.60>
        [00:03.80]<00:03.80>three<00:04.10> <00:04.20>four<00:04.50> <00:04.60>five<00:04.90>
        """, source: "Fixture")
        let map = PosterIntervals(track)
        let rows = track.lines.filter { !$0.text.isEmpty }
        try #require(rows.count == 3)
        #expect(!map.dense(lineID: rows[0].id, rate: 2))
        for row in rows.suffix(2) {
            #expect(!map.dense(lineID: row.id, rate: 1))
            #expect(!map.dense(lineID: row.id, rate: 1.5))
            #expect(map.dense(lineID: row.id, rate: 1.6))
            #expect(map.dense(lineID: row.id, rate: 2))
        }
        let short = TrackLyrics(contents: "[00:00.00]<00:00.00>a<00:00.10>b<00:00.20>c<00:00.30>d<00:00.40>", source: "Fixture")
        #expect(!PosterIntervals(short).dense(lineID: short.lines.first?.id, rate: 2))
    }

    @Test(arguments: [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
    func theWholeMoveFitsBetweenTheLastReleaseAndFirstAttack(_ rate: Double) throws {
        let track = TrackLyrics(contents: """
        [00:01]<00:01>One<00:02>
        [00:05]<00:05>Two<00:06>
        """, source: "Fixture")
        let map = PosterIntervals(track)
        func projection(_ time: Double, reduced: Bool = false) -> PosterIntervals.Projection {
            map.projection(at: time, theme: 12, reduced: reduced, rate: rate)
        }
        let change = try #require(projection(2).change)
        #expect(projection(2.0.nextDown).change == nil)
        #expect(change.start == 2 && abs(change.duration / rate - 0.55) < 1e-10)
        #expect(change.end <= 5 && change.fraction(at: 2) == 0)
        let quarter = 2 + 0.25 * change.duration
        #expect(abs(change.eased(at: quarter) - 0.15625) < 1e-10)
        #expect(projection(quarter).quiet?.current.time == 5)
        #expect(projection(quarter, reduced: true).change == nil)
        #expect(projection(quarter, reduced: true).quiet == projection(quarter).quiet)
        #expect(projection(change.end.nextDown).change == change)
        #expect(projection(change.end).change == nil)
        #expect(map.marker(at: change.end.nextDown, theme: 12, reduced: false, rate: rate) !=
                map.marker(at: change.end, theme: 12, reduced: false, rate: rate))
        #expect(projection(5.0.nextDown).quiet?.current.time == 5)
        #expect(projection(5).quiet == nil && projection(5).change == nil)
        // The result doesn't depend on how we got here (including a backward seek).
        #expect(projection(quarter).change == change)
    }

    @Test func stillPromotionAtShortGapsAndOnBothSidesOfABurst() throws {
        let track = TrackLyrics(contents: """
        [00:00]<00:00>A<00:01>
        [00:04]<00:04>B<00:05>
        [00:08]<00:08>C<00:08.2>
        [00:09.49]<00:09.49>D<00:09.6>
        [00:11.00]<00:11.00>E<00:12>
        [00:15.00]<00:15.00>F<00:18.70>
        [00:19.00]<00:19.00>G<00:22.701>
        [00:23.00]<00:23.00>H<00:24>
        """, source: "Fixture")
        let map = PosterIntervals(track)
        try #require(track.lines.count == 8)
        func change(_ id: Int, _ rate: Double = 1) -> PosterChange? {
            map.handover(to: track.lines[id].id, rate: rate)
        }
        // Two closely spaced starts, without five words anywhere near them.
        for line in track.lines { #expect(!map.dense(lineID: line.id, rate: 2)) }
        #expect(change(1) != nil)
        #expect(change(2) == nil && change(3) == nil && change(4) == nil)
        #expect(change(5) != nil)
        #expect(change(2, 0.5) != nil && change(3, 0.5) != nil)
        #expect(change(5, 2) == nil)
        #expect(change(6)?.end == 19)
        #expect(change(7) == nil && change(6, 2) == nil)
        #expect(change(7, 0.5) != nil)
        let boundary = TrackLyrics(contents: "[00:01]<00:01>One<00:02>\n[00:04]<00:04>Two<00:05>", source: "Fixture")
        #expect(PosterIntervals(boundary).change(at: 2, theme: 12, reduced: false, rate: 2) != nil)
        #expect(PosterIntervals(boundary).change(at: 2, theme: 23, reduced: false, rate: 2) == nil)
        for speed in [0, -1, Double.nan, .infinity] { #expect(change(1, speed) == nil) }
    }

    @Test func bundledDisplayAndNotice() throws {
        let phrase = "白い烏鵲が渡るうじゃくまだ光れ！"
        let face = LyricMVDisplayFace.japaneseBlock(for: phrase)
        #expect(face.fontName == "DelaGothicOne-Regular")
        #expect(LyricMVDisplayFace.supports(phrase, in: face))
        let file = try #require(Bundle.main.url(forResource: "DelaGothicOne-OFL", withExtension: "txt"))
        #expect(try String(contentsOf: file, encoding: .utf8).contains("SIL OPEN FONT LICENSE"))
    }
    @Test func localFacesSeparateTheScriptsAndScenes() {
        let names = [LyricMVScene.quiet, .rush, .breath, .returnHit].map { scene in
            let face = LyricMVFaces(scene)
            return [face.japanese.fontName, face.latin.fontName]
        }
        print("Poster type samples:", names)
        #expect(Set(names.map { $0[0] }).count >= 3)
        #expect(Set(names.map { $0[1] }).count >= 3)
    }
    @Test(arguments: [LyricMVPalette.fallback, LyricMVPalette(base: .paper, swatches: [.paper, .dark, .paper])])
    func backdropIsOneOpaqueSheetOfTheChosenGround(_ palette: LyricMVPalette) throws {
        let inks = LyricMVInks(palette: palette, scene: .returnHit, beat: .returnHit)
        let ground = inks.ground
        let expected = [ground.red, ground.green, ground.blue].map { Int(($0 * 255).rounded()) }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        for size in [CGSize(width: 48, height: 80), CGSize(width: 80, height: 48)] {
            let renderer = ImageRenderer(content: LyricMVBackdrop(inks: inks).frame(width: size.width, height: size.height))
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: image.width * image.height)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try #require(CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: 4 * image.width, space: space, bitmapInfo: format))
                context.draw(image, in: CGRect(origin: .zero, size: size))
            }
            // A profile conversion can round by a byte; a seam or translucent
            // pixel anywhere on the flat backdrop is not acceptable.
            let base = try #require(pixels.first)
            #expect(base.w == 255)
            for channel in 0..<3 { #expect(abs(Int(base[channel]) - expected[channel]) <= 1) }
            #expect(pixels.allSatisfy { $0 == base })
        }
    }

    @Test func firstPosterPresentationLocksEvenTheFallbackAgainstLateArt() {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let cover = LyricMVPalette(base: .paper, swatches: [.dark, .paper, .dark])
        for entry in [LyricMVPalette.fallback, cover] {
            let playback = PlaybackController(model: model)
            playback.holdPosterPalette(cover, for: UUID())
            #expect(playback.posterPalette == nil)
            playback.holdPosterPalette(entry, for: playback.itemID)
            playback.holdPosterPalette(.fallback, for: playback.itemID)
            playback.holdPosterPalette(cover, for: playback.itemID)
            #expect(playback.posterPalette == entry)
        }
    }

    @Test func onlyThePreviewLimitsLongLines() throws {
        let size: CGFloat = 34, width: CGFloat = 354
        let full = "Red thread through the harbour"
        let long = String(repeating: full + " ", count: 3)
        func measure(_ words: String, _ preview: Bool) -> CGFloat {
            let lyric = LyricWordText(words, showsReadings: true)
            let row = LyricRubyText(line: lyric, range: nil, ink: .white, weight: .semibold,
                                    selectable: false, scaledFontSize: size, karaoke: true, posterPreview: preview)
            let host = UIHostingController(rootView: row.fixedSize(horizontal: false, vertical: true))
            return host.sizeThatFits(in: CGSize(width: width, height: 1000)).height
        }
        let reserved = LoadedLyricsPanel.previewHeight(nil, fontSize: size, width: width, enlarged: true)
        let two = measure(full, false)
        #expect(two > measure("Red", false) && two <= reserved)
        #expect(measure(full, true) == two)
        #expect(measure(long, true) == two)
        #expect(measure(long, false) > reserved)
    }

    @Test func sunClearsMeasuredNextLineAtBothTextSizes() throws {
        let lyric = LyricWordText("朝の港へ", showsReadings: true)
        for scale in [CGFloat(1), 1.5] {
            for area in [CGSize(width: 354, height: 456), CGSize(width: 540, height: 156)] {
                let next = LyricRubyText(line: lyric, range: nil, ink: .white, weight: .semibold,
                                         selectable: false, scaledFontSize: 23 * scale, karaoke: true)
                let host = UIHostingController(rootView: next.fixedSize(horizontal: false, vertical: true))
                let measured = host.sizeThatFits(in: area).height
                #expect(measured > 0 && measured < area.height)
                let top = area.height - measured
                let stage = CGRect(x: 0, y: 0, width: area.width, height: top)
                for beat in [LyricMVBeat.hush, .wide] {
                    // Exercise the legacy path itself, not the now-solid stage.
                    let sun = LyricMVSun(center: LyricMVPalette.fallback.accentCenter, wide: beat == .wide,
                                         counter: .dark, lineInk: .paper)
                    for mirror in [false, true] {
                        let box = sun.path(in: stage, mirrored: mirror).boundingBoxOfPath
                        #expect(!box.isEmpty && stage.contains(box))
                        #expect(top - box.maxY >= 12 - 0.001)
                    }
                }
            }
        }
    }

    @Test func waitingAndCurrentCannotMerge() {
        typealias Swatch = LyricMVPalette.Swatch
        let blue = Swatch(red: 0.09, green: 0.1, blue: 0.225)
        let coral = Swatch(red: 1, green: 0.44, blue: 0.38)
        let palette = LyricMVPalette(base: blue, swatches: [coral, blue, .dark])
        for scene in [LyricMVScene.quiet, .rush, .returnHit, .breath] {
            let stage = LyricMVInks(palette: palette, scene: scene)
            let high = LyricMVInks(palette: palette, highContrast: true, scene: scene)
            let distinct = LyricMVInks(palette: palette, scene: scene, distinguish: true)
            #expect(!stage.block && high.block && distinct.block)
            #expect(stage.colors == distinct.colors)
            #expect(stage.ground == high.ground && stage.deck == high.deck)
            for inks in [stage, high, distinct] {
                #expect(inks.muted != inks.sung && inks.sung != inks.ink && inks.muted != inks.ink)
            }
        }
    }
}
