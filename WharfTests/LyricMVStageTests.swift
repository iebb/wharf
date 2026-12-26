import SwiftUI
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct LyricMVStageTests {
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
    @Test func solidForegroundAndReversalsStayReadable() {
        for palette in [LyricMVPalette.fallback,
                        LyricMVPalette(base: .paper, swatches: [.paper, .dark, .paper]),
                        LyricMVPalette(base: .dark, swatches: [.dark, .paper, .dark])] {
            for higher in [true, false] {
                let stage = LyricMVInks(palette: palette, highContrast: higher)
                for mark in [stage.ink, stage.accent, stage.muted] {
                    #expect(mark.contrast(with: stage.ground) >= (higher ? 7.0 : 4.5))
                }
            }
        }
    }
    @Test func allStageSurfacesSupportBothInks() {
        typealias Swatch = LyricMVPalette.Swatch
        let coral = Swatch(red: 1, green: 0.41, blue: 0.34)
        let indigo = Swatch(red: 0.06, green: 0.1, blue: 0.26)
        for base in [Swatch.paper, indigo, Swatch(red: 0.19, green: 0.24, blue: 0.56)] {
            let palette = LyricMVPalette(base: base, swatches: [coral, indigo, .dark])
            for high in [false, true] {
                for scene in [LyricMVScene.quiet, .rush, .returnHit, .breath] {
                    let stage = LyricMVInks(palette: palette, highContrast: high, scene: scene)
                    let surfaces = [stage.ground, stage.deck] + (stage.print == .solid ? [] : [stage.motif])
                    for surface in surfaces {
                        for mark in [stage.ink, stage.accent, stage.muted] {
                            #expect(mark.contrast(with: surface) >= (high ? 7 : 4.5))
                        }
                    }
                    if scene == .rush { #expect(stage.ground.red > stage.ground.blue) }
                }
            }
        }
    }
    @Test func localSunProofsCurrentWaitingAndLineOnlySeparately() throws {
        typealias Swatch = LyricMVPalette.Swatch
        let blue = Swatch(red: 0.09, green: 0.1, blue: 0.225)
        let coral = Swatch(red: 1, green: 0.44, blue: 0.38)
        let palette = LyricMVPalette(base: blue, swatches: [coral, blue, .dark])
        for beat in [LyricMVBeat.hush, .wide] {
            let inks = LyricMVInks(palette: palette, beat: beat)
            let sun = try #require(inks.sun)
            #expect(inks.motif == coral.separated(from: inks.ink, by: 3))
            #expect(inks.motif.red > 0.85)
            #expect(inks.motif.contrast(with: inks.ink) >= 3)
            #expect(inks.motif.contrast(with: sun.counter) >= 4.5)
            #expect(sun.counter == blue)
            #expect(sun.lineInk == inks.ground)
            #expect(!inks.block)
            #expect(LyricMVInks(palette: palette, highContrast: true, beat: beat).sun == nil)
            #expect(LyricMVInks(palette: palette, beat: beat, distinguish: true).block)
        }
        #expect(LyricMVInks(palette: palette, scene: .returnHit, beat: .returnHit).sun == nil)
        #expect(LyricMVInks(palette: palette, scene: .rush, beat: .rush).sun == nil)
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
                    let sun = try #require(LyricMVInks(palette: .fallback, beat: beat).sun)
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
            if scene == .quiet { #expect(!stage.block) }
            if scene == .rush || scene == .returnHit { #expect(stage.block) }
            if !stage.block {
                let ratio = stage.ink.contrast(with: stage.ground) / stage.muted.contrast(with: stage.ground)
                #expect(ratio >= 2.4)
                #expect(stage.muted.contrast(with: stage.motif) >= 4.5)
            }
            #expect(LyricMVInks(palette: palette, scene: scene, distinguish: true).block)
        }
    }
}
