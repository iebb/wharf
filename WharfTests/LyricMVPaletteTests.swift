import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct LyricMVPaletteTests {
    private typealias Swatch = LyricMVPalette.Swatch
    private typealias Pixel = (CGFloat, CGFloat, CGFloat, CGFloat)
    private let red: Pixel = (1, 0, 0, 1)
    private let green: Pixel = (0, 1, 0, 1)
    private let blue: Pixel = (0, 0, 1, 1)
    private let black: Pixel = (0, 0, 0, 1)
    private let white: Pixel = (1, 1, 1, 1)

    /// Larger than the sampler's grid, with equal-area bands and no assets.
    private func cover(_ stripes: [Pixel]) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 96 * stripes.count, height: 96,
                                             bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        for (i, pixel) in stripes.enumerated() {
            context.setFillColor(red: pixel.0, green: pixel.1, blue: pixel.2, alpha: pixel.3)
            context.fill(CGRect(x: i * 96, y: 0, width: 96, height: 96))
        }
        return try #require(context.makeImage())
    }

    @Test func samplesThreeFamiliesWithRepeatableTiesOnAWorker() async throws {
        let image = try cover([white, white, black, black, blue, blue, green, red])
        let palette = await Task.detached { LyricMVPalette.sample(image) }.value
        try #require(palette.swatches.count == 3)
        let first = palette.swatches[0]
        #expect(first.blue > max(first.red, first.green))
        #expect(palette.swatches.contains { $0.red > max($0.green, $0.blue) })
        #expect(palette.swatches.contains { $0.green > max($0.red, $0.blue) })
        for ink in palette.swatches {
            let spread = max(ink.red, ink.green, ink.blue) - min(ink.red, ink.green, ink.blue)
            #expect(spread > 0.3 && spread < 0.55)
        }
        for _ in 0..<4 { #expect(LyricMVPalette.sample(image) == palette) }
    }

    @Test func solidColorsTintBothTheBaseAndRelatedInks() throws {
        let warm = LyricMVPalette.sample(try cover([red]))
        let cool = LyricMVPalette.sample(try cover([blue]))
        #expect(warm.base.red > warm.base.blue)
        #expect(cool.base.blue > cool.base.red)
        #expect(warm.swatches.allSatisfy { $0.red > $0.blue })
        #expect(cool.swatches.allSatisfy { $0.blue > $0.red })
        for palette in [warm, cool] {
            try #require(palette.swatches.count == 3)
            #expect(palette.swatches[0] != palette.swatches[1])
            #expect(palette.swatches[0] != palette.swatches[2])
            #expect(palette.swatches[1] != palette.swatches[2])
            #expect(Swatch.paper.contrast(with: palette.base) > 7)
        }
    }

    @Test func paperAndMidnightCoversKeepOppositeGroundsAndInks() throws {
        let paper: Pixel = (0.99, 0.93, 0.80, 1)
        let rust: Pixel = (0.78, 0.23, 0.14, 1)
        let indigo: Pixel = (0.06, 0.09, 0.26, 1)
        let coral: Pixel = (0.98, 0.39, 0.34, 1)
        let day = LyricMVPalette.sample(try cover([paper, paper, rust, paper]))
        let night = LyricMVPalette.sample(try cover([indigo, coral, indigo, indigo]))
        #expect(day.base.red > 0.95 && day.base.green > 0.9)
        #expect(abs(day.base.blue - 0.8) < 0.03)
        #expect(day.ink.red < 0.1)
        #expect(night.base.red < 0.1 && night.base.green < 0.12)
        #expect(abs(night.base.blue - 0.26) < 0.03)
        #expect(night.ink.blue > 0.9)
        #expect(day.accent.green < night.accent.green)
        for palette in [day, night] {
            #expect(palette.ink.contrast(with: palette.base) >= 7)
            #expect(palette.accent.red > palette.accent.blue + 0.45)
            #expect(palette.secondary != palette.base)
            #expect(palette.secondary != palette.accent)
            #expect(palette.accent.readable(on: palette.base).contrast(with: palette.base) >= 4.5)
        }
    }

    @Test func retainingGroundCarriesTheExactStockAcrossSkipsAndReproofsTheIncomingSpot() throws {
        let paper: Pixel = (0.99, 0.93, 0.80, 1)
        let indigo: Pixel = (0.06, 0.09, 0.26, 1)
        let coral: Pixel = (0.98, 0.39, 0.34, 1)
        let day = LyricMVPalette.sample(try cover([paper, paper, blue, paper]))
        let night = LyricMVPalette.sample(try cover([indigo, coral, indigo, indigo]))
        let entries: [LyricMVPalette] = [day, night, .fallback]
        let light = LyricMVInks(palette: day), dark = LyricMVInks(palette: night)
        #expect(light.ground.isPale && !light.ink.isPale)
        #expect(light.ground.red > light.ground.blue && light.sig.blue > light.sig.red)
        #expect(!dark.ground.isPale && dark.ink.isPale)
        #expect(dark.ground.blue > dark.ground.red && dark.sig.red > dark.sig.blue)
        for first in entries {
            var previous = first
            for entry in entries + Array(entries.reversed()) {
                let held = entry.retainingGround(of: previous)
                #expect(held.base == first.base && held.ink == first.ink)
                #expect(held.swatches == entry.swatches && held.field == entry.field)
                #expect(held.compactSpot == entry.compactSpot && held.accentCenter == entry.accentCenter)
                #expect(held == entry.retainingGround(of: first))
                for high in [false, true] {
                    let initial = LyricMVInks(palette: first, highContrast: high)
                    let inks = LyricMVInks(palette: held, highContrast: high)
                    #expect(inks.ground == initial.ground && inks.deck == initial.deck)
                    #expect(inks.t1 == initial.t1 && inks.t2 == initial.t2)
                    #expect(inks.ink == initial.ink && inks.sung == initial.sung && inks.muted == initial.muted)
                    #expect(inks.sig.contrast(with: inks.t2) >= (high ? 7 : 5.6))
                    #expect(inks.onSig.contrast(with: inks.sig) >= (high ? 7 : 5.6))
                    #expect((inks.sig.red > inks.sig.blue) == (entry == night))
                }
                previous = held
            }
        }
    }

    @Test func unsuitableFieldsUseTheSameNavyAndBlueAsMissingArtwork() throws {
        let bad = Swatch(red: .nan, green: 0, blue: 0)
        #expect(LyricMVPalette(base: .paper, swatches: []) == .fallback)
        #expect(LyricMVPalette(base: bad, swatches: [.paper, .dark, .paper]) == .fallback)
        #expect(LyricMVPalette(base: .paper, swatches: [bad, .dark, .paper]) == .fallback)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 48, height: 48,
                                             bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.clear(CGRect(x: 0, y: 0, width: 48, height: 48))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 10, y: 10, width: 2, height: 2))
        let image = try #require(context.makeImage())
        #expect(LyricMVPalette.sample(image) == .fallback)
    }

    @Test func monochromeArtworkStaysNeutral() throws {
        let gray: Pixel = (0.52, 0.52, 0.52, 1)
        #expect(LyricMVPalette.sample(nil) == .fallback)
        #expect(LyricMVPalette.sample(nil, orientation: .right) == .fallback)
        for stripes in [[white], [black], [gray], [black, gray, white]] {
            let palette = LyricMVPalette.sample(try cover(stripes))
            #expect(palette != .fallback)
            #expect(palette.ink.contrast(with: palette.base) >= 7)
            #expect(palette.swatches.count == 3)
            #expect(palette.accent != palette.secondary)
            let emphasis = palette.accent.readable(on: palette.base)
            for color in palette.swatches + [palette.base, palette.ink, emphasis] {
                #expect(color.red == color.green && color.green == color.blue)
            }
        }
        let pastel = LyricMVPalette.sample(try cover([(1, 0.76, 0.84, 1)]))
        let muted = LyricMVPalette.sample(try cover([(0.46, 0.51, 0.54, 1)]))
        #expect(pastel.base.red > pastel.base.blue && pastel.base.blue > pastel.base.green)
        #expect(muted.base.blue > muted.base.green && muted.base.green > muted.base.red)
    }

    /// Raw, top-to-bottom rows. A coral mark occupies just 1% of two gray fields.
    private func detailCover() throws -> CGImage {
        let width = 48, height = 32
        var bytes = [UInt8]()
        for y in 0..<height {
            for x in 0..<width {
                let shade: UInt8 = x < 16 ? 85 : 219
                let mark = (34..<38).contains(x) && (2..<6).contains(y)
                bytes.append(contentsOf: mark ? [244, 77, 53, 255] : [shade, shade, shade, 255])
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: width * 4, space: space, bitmapInfo: info, provider: provider,
                                    decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    @Test func smallVividDetailWinsAndTracksAllDisplayedOrientations() throws {
        let image = try detailCover()
        let original = LyricMVPalette.sample(image)
        #expect(original.base.red > 0.8)
        #expect(original.accent.red > original.accent.blue + 0.5)
        #expect(abs(original.secondary.red - 85.0 / 255) < 0.01)
        let positions: [(UIImage.Orientation, CGFloat, CGFloat)] = [
            (.up, 0.75, 0.125), (.down, 0.25, 0.875), (.right, 0.875, 0.75), (.left, 0.125, 0.25),
            (.upMirrored, 0.25, 0.125), (.downMirrored, 0.75, 0.875),
            (.leftMirrored, 0.125, 0.75), (.rightMirrored, 0.875, 0.25)
        ]
        for (orientation, x, y) in positions {
            let palette = LyricMVPalette.sample(image, orientation: orientation)
            #expect(palette.swatches == original.swatches)
            #expect(palette.base == original.base)
            #expect(abs(palette.accentCenter.x - x) < 0.001)
            #expect(abs(palette.accentCenter.y - y) < 0.001)
        }
    }

    @Test func accentCenterWeightsVisibleAreaByOpacity() throws {
        let thinRed: Pixel = (1, 0, 0, 0.6)
        let palette = LyricMVPalette.sample(try cover([thinRed, white, white, red]))
        let expected: CGFloat = (0.6 * 0.125 + 0.875) / 1.6
        #expect(abs(palette.accentCenter.x - expected) < 0.02)
        #expect(abs(palette.accentCenter.y - 0.5) < 0.01)
    }

    @Test func ignoresFaintPixelsAndUnpremultipliesVisibleOnes() throws {
        let clear: Pixel = (0, 0, 0, 0)
        let faint: Pixel = (1, 0, 0, 0.2)
        let transparent = LyricMVPalette.sample(try cover([clear]))
        #expect(transparent == .fallback)
        let empty = LyricMVPalette.sample(try cover([clear, faint]))
        #expect(empty == .fallback)
        let mostlyFaint = LyricMVPalette.sample(try cover([faint, faint, faint, blue]))
        #expect(mostlyFaint.swatches.allSatisfy { $0.blue > $0.red })

        let translucent = LyricMVPalette.sample(try cover([(0.80, 0.38, 0.16, 0.65)]))
        let opaque = LyricMVPalette.sample(try cover([(0.80, 0.38, 0.16, 1)]))
        #expect(translucent != .fallback)
        for (a, b) in zip(translucent.swatches, opaque.swatches) {
            #expect(abs(a.red - b.red) < 0.01)
            #expect(abs(a.green - b.green) < 0.01)
            #expect(abs(a.blue - b.blue) < 0.01)
        }
    }

    @Test func contrastUsesLinearLightAndReadableInkKeepsPassingColors() throws {
        let zero = Swatch(red: 0, green: 0, blue: 0)
        let one = Swatch(red: 1, green: 1, blue: 1)
        let gray = Swatch(red: 0.5, green: 0.5, blue: 0.5)
        #expect(abs(zero.contrast(with: one) - 21) < 0.0001)
        #expect(abs(gray.contrast(with: zero) - 5.2808) < 0.0001)
        #expect(gray.contrast(with: gray) == 1)
        let palette = LyricMVPalette.sample(try cover([red, green, blue]))
        let middle = Swatch(red: 0.46, green: 0.46, blue: 0.46)
        let colors = palette.swatches + [palette.base, .paper, .dark, middle]
        for ink in colors {
            for surface in colors {
                let text = ink.readable(on: surface)
                #expect(text.contrast(with: surface) >= 4.5)
                #expect(text.contrast(with: surface) == surface.contrast(with: text))
                if ink.contrast(with: surface) >= 4.5 { #expect(text == ink) }
            }
        }
    }
}
