import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct LyricMVPigmentTests {
    private typealias Swatch = LyricMVPalette.Swatch

    @Test func paperCoverRustLiftsWithoutWashingOut() {
        let rust = Swatch(red: 184 / 255, green: 66 / 255, blue: 36 / 255) // #B84224
        let ink = Swatch(red: 72 / 255, green: 26 / 255, blue: 13 / 255) // #481A0D
        let blaze = rust.separated(from: ink, by: 4.6)
        #expect(blaze.contrast(with: ink) >= 4.6)
        // Design reference #E76D4E, allowing for one lightness step and rounding.
        #expect(abs(blaze.red * 255 - 231) < 3)
        #expect(abs(blaze.green * 255 - 109) < 3)
        #expect(abs(blaze.blue * 255 - 78) < 3)
    }

    @Test func passingVividPigmentIsUnchanged() {
        let coral = Swatch(red: 254 / 255, green: 81 / 255, blue: 77 / 255)
        let navy = Swatch(red: 12 / 255, green: 25 / 255, blue: 93 / 255)
        #expect(coral.separated(from: navy, by: 4.6) == coral)
    }

    @Test func neutralPigmentsStopAtFirstPassingLightnessStepInEitherDirection() {
        let light = Swatch.blackPoint.separated(from: .blackPoint, by: 4.6)
        let dark = Swatch.paperWhite.separated(from: .paperWhite, by: 8.5)
        // A neutral's linear luminance is L³. These are the first 0.005 steps
        // past the two thresholds, measured from L = 0 and L = 1 respectively.
        for (result, lightness) in [(light, 0.565), (dark, 0.415)] {
            #expect(result.red == result.green && result.green == result.blue)
            let expected = 1.055 * pow(lightness * lightness * lightness, 1 / 2.4) - 0.055
            #expect(abs(result.red - expected) < 1e-9)
        }
        #expect(light.contrast(with: .blackPoint) >= 4.6)
        #expect(dark.contrast(with: .paperWhite) >= 8.5)
    }

    @Test func greyShapeTakesTheShorterPathWhenEitherDirectionCanPass() {
        let grey = Swatch(red: 0.5, green: 0.5, blue: 0.5)
        let shape = grey.separated(from: grey, by: 3)
        #expect(shape.contrast(with: grey) >= 3)
        #expect(shape.red < grey.red)
        #expect(shape.red == shape.green && shape.green == shape.blue)
    }

    @Test func darkeningSaturatedOrangeOnlyReducesChromaToTheGamutBoundary() {
        let orange = Swatch(red: 1, green: 0.5, blue: 0)
        let cool = orange.separated(from: .paperWhite, by: 8.5)
        #expect(cool.contrast(with: .paperWhite) >= 8.5)
        // The same hue on this gamut edge keeps B = 0 and the linear G:R ratio.
        #expect((0...0.0001).contains(cool.blue))
        func linear(_ c: Double) -> Double { pow((c + 0.055) / 1.055, 2.4) }
        #expect(abs(linear(cool.green) / linear(cool.red) - linear(orange.green)) < 0.0001)
    }
}
