import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct MVColorsTests {
    private typealias Pigment = LyricMVPalette.Swatch
    private let beats: [LyricMVBeat?] = [nil, .hush, .wide, .far, .rush, .call, .steps, .page, .returnHit]
    private let scenes: [LyricMVScene] = [.quiet, .rush, .breath, .returnHit]
    private let ivory = Pigment(red: 1, green: 0.94, blue: 0.80)
    private let indigo = Pigment(red: 0.06, green: 0.10, blue: 0.26)
    private let coral = Pigment(red: 1, green: 0.41, blue: 0.34)
    private let red = Pigment(red: 1, green: 0, blue: 0)

    private var palettes: [LyricMVPalette] {
        [
            .fallback,
            .init(base: ivory, swatches: [indigo, coral, .dark], compactSpot: false),
            .init(base: indigo, swatches: [coral, ivory, .dark]),
            .init(base: .paperWhite, swatches: [red, .blackPoint, .paperWhite]),
            .init(base: .blackPoint, swatches: [.blackPoint, .blackPoint, .blackPoint]),
            .init(base: red, swatches: [red, .dark, .paper])
        ]
    }

    @Test(arguments: 1...24)
    func oneGroundAndControlBandForEveryBeatAndScene(theme: Int) {
        for palette in palettes {
            for high in [false, true] {
                let reference = LyricMVInks(palette: palette, highContrast: high)
                for scene in scenes {
                    for beat in beats {
                        let page = LyricMVInks(palette: palette, highContrast: high, scene: scene,
                                               beat: beat, theme: theme)
                        #expect(page.ground == reference.ground && page.deck == reference.ground)
                        #expect(page.colors == reference.colors)
                        #expect(page.sun == nil && page.motif == reference.ground)
                    }
                }
            }
        }
    }

    @Test func entryChoosesTheStockAndSignal() {
        let fallback = LyricMVInks(palette: .fallback)
        #expect(fallback.ground == Pigment(red: 16 / 255, green: 24 / 255, blue: 42 / 255))
        #expect(fallback.sig == Pigment(red: 163 / 255, green: 215 / 255, blue: 1))
        let day = LyricMVInks(palette: .init(base: ivory, swatches: [red, indigo, .dark]))
        let night = LyricMVInks(palette: .init(base: indigo, swatches: [coral, ivory, .dark]))
        #expect(day.ground.isPale && !day.ink.isPale)
        #expect(day.ground.red > day.ground.green && day.ground.green > day.ground.blue)
        #expect(!night.ground.isPale && night.ink.isPale)
        #expect(night.ground.blue > night.ground.red + 0.1 && night.ground != fallback.ground)
        #expect(day.sig.red > day.sig.blue && night.sig.red > night.sig.blue)
        let neutral = LyricMVInks(palette: .init(base: indigo, swatches: [.dark, .blackPoint, .paperWhite]))
        #expect(neutral.sig == fallback.sig)
        #expect(neutral.ground == night.ground && neutral.t1 == night.t1 && neutral.t2 == night.t2)
    }

    @Test func increaseContrastStrengthensTheTypeNotTheStage() {
        for palette in palettes {
            let base = LyricMVInks(palette: palette)
            let high = LyricMVInks(palette: palette, highContrast: true)
            #expect(base.ground == high.ground && base.t1 == high.t1 && base.t2 == high.t2)
            #expect(base.deck == high.deck && base.ground == high.deck)
            #expect(high.ink == (base.ground.isPale ? .blackPoint : .paperWhite))
            for (normal, stronger) in [(base.ink, high.ink), (base.muted, high.muted),
                                       (base.sung, high.sung), (base.sig, high.sig)] {
                #expect(stronger.contrast(with: high.t2) > normal.contrast(with: base.t2))
            }
        }
    }

    private func rounded(_ color: Pigment) -> Pigment {
        func byte(_ c: Double) -> Double { (c * 255).rounded() / 255 }
        return Pigment(red: byte(color.red), green: byte(color.green), blue: byte(color.blue))
    }

    private func saturatedRed(_ color: Pigment) -> Bool {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let r = linear(color.red), g = linear(color.green), b = linear(color.blue)
        return r > 0 && r >= 0.8 * (r + g + b)
    }

    @Test func marksAndReadingsClearEveryMaterialIncludingRoundedEdges() {
        for palette in palettes {
            for high in [false, true] {
                let page = LyricMVInks(palette: palette, highContrast: high)
                let marks = [page.ink, page.muted, page.sung, page.sig, page.accent, page.now, page.hot]
                let surfaces = [page.ground, page.deck, page.t1, page.t2, page.dark, page.deep, page.mid]
                let minimum = high ? 7.0 : 5.6
                for surface in surfaces {
                    let delta = abs(surface.luminance - page.ground.luminance)
                    #expect(delta <= (page.ground.isPale ? 0.11 : 0.07))
                    #expect(marks.allSatisfy { $0.contrast(with: surface) >= minimum })
                    for amount in [0.0, 0.25, 0.5, 0.75, 1.0] {
                        let edge = rounded(surface.mixed(with: page.t2, amount: amount))
                        #expect(marks.allSatisfy { rounded($0).contrast(with: edge) >= minimum })
                    }
                }
                #expect(page.t1 != page.ground && page.t2 != page.t1)
                #expect(page.onSig.contrast(with: page.sig) >= minimum)
                #expect(rounded(page.onSig).contrast(with: rounded(page.sig)) >= minimum)
                let button = page.ground.mixed(with: page.ink, amount: 0.13)
                #expect(page.ink.contrast(with: button) >= minimum)
                #expect((marks + surfaces).allSatisfy { !saturatedRed(rounded($0)) })
            }
        }
    }

    @Test @MainActor func paperShapesAndLineGuidesClearTheirLocalSurfaces() {
        for palette in palettes {
            for high in [false, true] {
                for theme in [1, 2, 3, 4, 6, 8, 9, 10, 11, 14, 15, 16, 17, 20, 21, 22, 24] {
                    let page = LyricMVInks(palette: palette, highContrast: high, theme: theme)
                    let tone = PosterPairDrawing.Tone(inks: page, surface: page.t2, signal: page.sig, next: false)
                    let small = PosterPairDrawing.Tone(inks: page, surface: page.t2, signal: page.sig, next: true)
                    let type = [tone.full, tone.waiting, tone.sung, tone.onLive, small.waiting].map { rounded($0) }
                    for surface in [page.ground, page.t1, page.t2] {
                        let delta = abs(surface.luminance - page.ground.luminance)
                        #expect(delta <= (page.ground.isPale ? 0.11 : 0.07))
                        let printed = rounded(surface)
                        #expect(type.allSatisfy { $0.contrast(with: printed) >= (high ? 7.0 : 4.5) })
                        #expect(rounded(tone.onLive).contrast(with: printed) >= 3.0)
                    }
                }
            }
        }
    }

    @Test func extremePigmentsAndMidtonesNeverReverseInsideTheArtwork() {
        let gray = Pigment(red: 0.5, green: 0.5, blue: 0.5)
        let green = Pigment(red: 0, green: 1, blue: 0)
        let blue = Pigment(red: 0, green: 0, blue: 1)
        let samples: [Pigment] = [.blackPoint, .paperWhite, gray, red, green, blue, ivory, indigo, coral]
        for base in samples {
            for spot in samples {
                let palette = LyricMVPalette(base: base, swatches: [spot, .dark, .paper])
                for high in [false, true] {
                    let page = MVColors(palette: palette, highContrast: high)
                    let minimum = high ? 7.0 : 5.6
                    let marks = [page.ink, page.muted, page.sung, page.sig]
                    for material in [page.ground, page.t1, page.t2] {
                        #expect(marks.allSatisfy { rounded($0).contrast(with: rounded(material)) >= minimum })
                        #expect(marks.allSatisfy { $0.isPale != material.isPale })
                    }
                    #expect(!saturatedRed(rounded(page.sig)) && !saturatedRed(rounded(page.ground)))
                }
            }
        }
    }
}
