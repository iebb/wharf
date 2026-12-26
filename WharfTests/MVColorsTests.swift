import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct MVColorsTests {
    private typealias Pigment = LyricMVPalette.Swatch
    private let beats: [LyricMVBeat] = [.hush, .wide, .far, .rush, .call, .steps, .page, .returnHit]

    @Test func noArtUsesTheFiveWharfGroundsAndReversesTheHotMark() {
        let night = Pigment(red: 14 / 255, green: 42 / 255, blue: 71 / 255)
        let hot = Pigment(red: 120 / 255, green: 181 / 255, blue: 1)
        let deep = Pigment(red: 27 / 255, green: 70 / 255, blue: 108 / 255)
        let mid = Pigment(red: 51 / 255, green: 101 / 255, blue: 140 / 255)
        let light = Pigment(red: 233 / 255, green: 241 / 255, blue: 254 / 255)
        let paper = Pigment(red: 245 / 255, green: 247 / 255, blue: 250 / 255)
        func grounds(_ theme: Int) -> [Pigment] {
            beats.map { LyricMVInks(palette: .fallback, beat: $0, theme: theme).ground }
        }
        #expect(grounds(2) == [night, night, deep, hot, hot, mid, deep, light])
        #expect(grounds(8) == [night, night, night, deep, night, mid, night, hot])
        #expect(grounds(10) == [deep, night, mid, hot, mid, hot, deep, light])
        #expect(grounds(24) == Array(repeating: light, count: 8))
        let rush = LyricMVInks(palette: .fallback, beat: .rush, theme: 2)
        #expect(rush.sig == night && rush.onSig == hot)
        #expect(rush.t1 == hot.mixed(with: light, amount: 0.14))
        #expect(rush.t2 == hot.mixed(with: light, amount: 0.28))
        let hush = LyricMVInks(palette: .fallback, beat: .hush, theme: 2)
        #expect(hush.ink == paper && hush.sig == hot && hush.onSig == night)
        #expect(hush.t1 == night.mixed(with: paper, amount: 0.09))
        #expect(hush.t2 == night.mixed(with: paper, amount: 0.18))
    }

    @Test func paleSleeveReversesHomeAndUsesTheUncappedSpot() {
        let light = Pigment(red: 1, green: 0.93, blue: 0.8)
        let dark = Pigment(red: 0.04, green: 0.06, blue: 0.18)
        let vivid = Pigment(red: 1, green: 0.34, blue: 0.26)
        let mid = Pigment(red: 0.3, green: 0.4, blue: 0.62)
        let palette = LyricMVPalette(base: light, swatches: [.paper, mid, dark], field: vivid)
        let home = LyricMVInks(palette: palette, beat: .hush, theme: 3)
        let away = LyricMVInks(palette: palette, beat: .returnHit, theme: 3)
        #expect(home.ground == light && away.paper == light)
        #expect(home.ink == dark && away.ground == dark)
        #expect(home.sig == vivid && home.onSig == dark)
        #expect(home.now.contrast(with: home.t1) >= 3.0)
    }

    @Test func anAccentPageNeverRepeatsItsDarkMarkOnWaitingShapes() {
        let cream = Pigment(red: 1, green: 0.94, blue: 0.8)
        let night = Pigment(red: 0.0, green: 0.25, blue: 0.23)
        let coral = Pigment(red: 1, green: 0.48, blue: 0.31)
        let art = LyricMVPalette(base: cream, swatches: [coral, night, night])
        for theme in [9, 11] {
            let page = LyricMVInks(palette: art, beat: .rush, theme: theme)
            #expect(page.groundRole == .hot)
            #expect(page.sig == page.dark)
            #expect(page.deep.contrast(with: page.dark) > 1.4)
            #expect(page.mid.contrast(with: page.deep) > 1.4)
            #expect(page.paper.contrast(with: page.mid) >= 5.6)
        }
    }

    @Test func waitingAndSungStopAtTheLastPassingTwoPercentStep() {
        let colors = LyricMVInks(palette: .fallback, beat: .hush, theme: 12)
        for (result, minimum) in [(colors.muted, 4.5), (colors.sung, 5.6)] {
            let candidates = (0...31).map { colors.ink.mixed(with: colors.ground, amount: Double($0) * 0.02) }
            #expect(result == candidates.last { $0.contrast(with: colors.ground) >= minimum })
        }
    }

    @Test func allPrintsKeepControlsWordsAndMarksReadableWithoutTintingGreyArt() {
        let grey = Pigment(red: 0.45, green: 0.45, blue: 0.45)
        let flat = LyricMVPalette(base: grey, swatches: [grey, grey, grey])
        for theme in 2...24 {
            for beat in beats {
                for high in [false, true] {
                    let colors = LyricMVInks(palette: flat, highContrast: high, beat: beat, theme: theme)
                    #expect(colors.print == .solid && colors.highContrast == high)
                    let minimum = high ? 7.0 : 4.6
                    #expect(colors.ink.contrast(with: colors.ground) >= minimum)
                    #expect(colors.ink.contrast(with: colors.deck) >= minimum)
                    #expect(colors.onSig.contrast(with: colors.sig) >= minimum)
                    #expect(colors.muted.contrast(with: colors.ground) >= (high ? 7 : 4.5))
                    #expect(colors.sung.contrast(with: colors.ground) >= min(5.6, colors.ink.contrast(with: colors.ground)))
                    if high { #expect(colors.muted == colors.ink && colors.sung == colors.ink) }
                    let pigments = [colors.ground, colors.ink, colors.muted, colors.sung, colors.sig,
                                    colors.onSig, colors.now, colors.t1, colors.t2, colors.dark, colors.paper,
                                    colors.deep, colors.mid, colors.hot]
                    #expect(pigments.allSatisfy { $0.red == $0.green && $0.green == $0.blue })
                }
            }
        }
    }
}
