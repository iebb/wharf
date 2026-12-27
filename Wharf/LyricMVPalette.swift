import CoreGraphics
import SwiftUI
import UIKit

/// Opaque sRGB inks. Keep the result, not the cover or its sampling buffer.
nonisolated struct LyricMVPalette: Sendable, Equatable {
    struct Swatch: Sendable, Equatable {
        let red, green, blue: Double

        static let paper = Self(red: 0.985, green: 0.963, blue: 0.910)
        static let dark = Self(red: 0.055, green: 0.058, blue: 0.072)
        private static let white = Self(red: 1, green: 1, blue: 1)
        private static let black = Self(red: 0, green: 0, blue: 0)

        var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }
        var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: 1) }

        func mixed(with other: Self, amount: Double) -> Self {
            let t = min(1, max(0, amount))
            return Self(red: red + (other.red - red) * t,
                        green: green + (other.green - green) * t,
                        blue: blue + (other.blue - blue) * t)
        }

        private var linearRGB: SIMD3<Double> {
            func linear(_ c: Double) -> Double {
                c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return SIMD3(linear(red), linear(green), linear(blue))
        }

        private static func luminance(of rgb: SIMD3<Double>) -> Double {
            0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
        }

        var luminance: Double { Self.luminance(of: linearRGB) }

        fileprivate var isDisplayable: Bool {
            (0...1).contains(red) && (0...1).contains(green) && (0...1).contains(blue)
        }

        /// WCAG contrast ratio of two final (already composited) colors, 1...21.
        func contrast(with other: Self) -> Double {
            let a = luminance, b = other.luminance
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }

        /// An off-white or near-black drawn from the surface itself. On middle
        /// tones keep all the contrast available from pure black or white.
        var contrastingInk: Self {
            let end = contrast(with: .white) > contrast(with: .black) ? Self.white : Self.black
            let tinted = mixed(with: end, amount: 0.96)
            return tinted.contrast(with: self) >= 7 ? tinted : end
        }

        func readable(on background: Self) -> Self {
            guard contrast(with: background) < 4.5 else { return self }
            return adjusted(toward: background.contrastingInk, against: background, minimum: 4.5)
        }

        /// Keep light paper and deep pigments intact. Only push midtones far
        /// enough to leave headroom for both the main ink and quieter readings.
        fileprivate var ground: Self {
            let light = luminance > 0.22
            return adjusted(toward: light ? .white : .black, against: light ? .black : .white, minimum: 8)
        }

        func adjusted(toward end: Self, against other: Self, minimum: Double) -> Self {
            guard contrast(with: other) < minimum else { return self }
            var low = 0.0, high = 1.0
            for _ in 0..<8 {
                let t = (low + high) / 2
                if mixed(with: end, amount: t).contrast(with: other) >= minimum { high = t }
                else { low = t }
            }
            return mixed(with: end, amount: high)
        }

        fileprivate var chroma: Double { max(red, green, blue) - min(red, green, blue) }

        fileprivate func distance(to other: Self) -> Double {
            max(abs(red - other.red), abs(green - other.green), abs(blue - other.blue))
        }

        /// Cap fluorescent primaries at poster scale without shifting hue.
        fileprivate var pigment: Self {
            guard chroma > 0.54 else { return self }
            let mid = (max(red, green, blue) + min(red, green, blue)) / 2
            return mixed(with: Self(red: mid, green: mid, blue: mid), amount: 1 - 0.54 / chroma)
        }
    }

    let base: Swatch
    let ink: Swatch
    /// Three pigments in role order. Sparse covers use related shades.
    let swatches: [Swatch]
    var accent: Swatch { swatches[0] }
    var secondary: Swatch { swatches[1] }
    /// Alpha-weighted center of the accent, normalized from the displayed top left.
    let accentCenter: CGPoint
    /// Keep the actual pigment and coverage as well as the quieter spot inks.
    let field: Swatch
    let compactSpot: Bool
    // Only the already-proofed value is selected when Increase Contrast changes.
    let colors, increasedColors: MVColors

    init(base: Swatch, swatches: [Swatch], accentCenter: CGPoint = CGPoint(x: 0.5, y: 0.5),
         field: Swatch? = nil, compactSpot: Bool = true) {
        guard let accent = swatches.first, base.isDisplayable, swatches.allSatisfy(\.isDisplayable),
              field?.isDisplayable != false else {
            self = .fallback
            return
        }
        self.base = base
        self.ink = base.contrastingInk
        self.swatches = swatches
        self.accentCenter = accentCenter
        self.field = field ?? accent
        self.compactSpot = compactSpot
        colors = MVColors(base: base, accent: accent, highContrast: false)
        increasedColors = MVColors(base: base, accent: accent, highContrast: true)
    }

    /// A skip, immediate vocal or still presentation may need the existing
    /// sheet. Re-proof the new entry's spot against it; never sample again.
    func retainingGround(of previous: Self) -> Self {
        guard base != previous.base else { return self }
        return Self(base: previous.base, swatches: swatches, accentCenter: accentCenter,
                    field: field, compactSpot: compactSpot)
    }

    static let fallback = Self(base: MVColors.navy, swatches: [
        MVColors.neutralSignal,
        Swatch(red: 0.410, green: 0.475, blue: 0.510),
        Swatch(red: 0.805, green: 0.815, blue: 0.780)
    ])

    private struct Band {
        var weight = 0.0, red = 0.0, green = 0.0, blue = 0.0, x = 0.0, y = 0.0

        private(set) var minX = 1.0, minY = 1.0, maxX = 0.0, maxY = 0.0
        var compact: Bool { maxX - minX < 0.55 && maxY - minY < 0.55 }

        mutating func add(_ color: Swatch, x: Double, y: Double, weight w: Double) {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
            weight += w
            red += color.red * w
            green += color.green * w
            blue += color.blue * w
            self.x += x * w
            self.y += y * w
        }

        var mean: Swatch { Swatch(red: red / weight, green: green / weight, blue: blue / weight) }

        // Rotation and reflection commute with a weighted mean. Transform the
        // centroid once instead of allocating another oriented bitmap.
        func center(in orientation: UIImage.Orientation) -> CGPoint {
            let u = x / weight, v = y / weight
            switch orientation {
            case .up: return CGPoint(x: u, y: v)
            case .down: return CGPoint(x: 1 - u, y: 1 - v)
            case .right: return CGPoint(x: 1 - v, y: u)
            case .left: return CGPoint(x: v, y: 1 - u)
            case .upMirrored: return CGPoint(x: 1 - u, y: v)
            case .downMirrored: return CGPoint(x: u, y: 1 - v)
            case .leftMirrored: return CGPoint(x: v, y: u)
            case .rightMirrored: return CGPoint(x: 1 - v, y: 1 - u)
            @unknown default: return CGPoint(x: u, y: v)
            }
        }
    }

    static func sample(_ image: CGImage?) -> Self {
        sample(image, orientation: .up)
    }

    /// Synchronous worker entry point. Call once off the main actor per cover,
    /// with the original CGImage and the corresponding UIImage.imageOrientation.
    static func sample(_ image: CGImage?, orientation: UIImage.Orientation) -> Self {
        guard let image, !image.isMask, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return .fallback }
        let width = min(48, image.width), height = min(48, image.height)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                              CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return .fallback }

        // Five lightness ranges, each with neutrals and two chroma levels
        // across twelve hue sectors. Paper counts toward ground just like paint.
        let hues = 12, stride = 1 + 2 * hues
        var bands = [Band](repeating: Band(), count: 5 * stride)
        var visible = 0.0
        for pixel in 0..<(width * height) {
            let i = pixel * 4
            let alpha = Double(rgba[i + 3])
            guard alpha >= 128 else { continue }
            let opacity = alpha / 255
            visible += opacity
            let r = Double(rgba[i]) / alpha, g = Double(rgba[i + 1]) / alpha, b = Double(rgba[i + 2]) / alpha
            let color = Swatch(red: r, green: g, blue: b)
            let lightness = (min(r, g, b) + max(r, g, b)) / 2
            var index = min(4, Int(lightness * 5)) * stride
            if color.chroma >= 0.11 {
                let angle = atan2(sqrt(3.0) * (g - b), 2 * r - g - b)
                let sector = Int((angle * Double(hues) / (2 * .pi)).rounded())
                index += 1 + (sector + hues) % hues + (color.chroma >= 0.34 ? hues : 0)
            }
            bands[index].add(color, x: (Double(pixel % width) + 0.5) / Double(width),
                             y: (Double(pixel / width) + 0.5) / Double(height), weight: opacity)
        }
        // A few opaque flecks on a transparent sleeve are not a usable field.
        guard visible >= Double(width * height) * 0.01,
              let dominant = bands.max(by: { $0.weight < $1.weight }) else { return .fallback }
        let source = dominant.mean
        let base = source.ground

        // A tiny distinct, saturated mark can outrank a broad gray field. Ignore
        // isolated resampling noise (<6 samples on a fully opaque 48² sleeve).
        let candidates = bands.filter {
            $0.weight >= visible * 0.0025 && $0.mean.distance(to: source) > 0.13 &&
                $0.mean.pigment.distance(to: base) > 0.1
        }
        func score(_ band: Band) -> Double {
            let color = band.mean
            return (0.4 + sqrt(band.weight / visible)) * (0.12 + color.chroma) * (0.3 + color.distance(to: source))
        }
        var inks = [Swatch]()
        let ranked = candidates.sorted { score($0) > score($1) }
        for band in ranked {
            // Only the accent may come from a fleck. Prefer a substantial
            // second field, or mix a shade from the ground and accent below.
            if !inks.isEmpty && band.weight < visible * 0.025 { continue }
            let color = band.mean.pigment
            guard inks.allSatisfy({ color.distance(to: $0) > 0.13 }) else { continue }
            inks.append(color)
            if inks.count == 3 { break }
        }
        if inks.isEmpty { inks.append(source.pigment.mixed(with: base.contrastingInk, amount: 0.46)) }
        if inks.count == 1 { inks.append(base.mixed(with: inks[0], amount: 0.48)) }
        if inks.count == 2 { inks.append(base.mixed(with: inks[0], amount: 0.76)) }
        let spot = ranked.first ?? dominant
        return Self(base: base, swatches: inks, accentCenter: spot.center(in: orientation),
                    field: spot.mean, compactSpot: spot.compact)
    }
}


extension LyricMVPalette.Swatch {
    var saturationSpan: Double { chroma }
    var isPale: Bool { luminance > 0.36 }
    static var blackPoint: Self { .black }

    static var paperWhite: Self { .white }

    /// Try the nearest OKLCH lightness steps first. For a midtone ink both
    /// directions can work; skip any side that can't reach the required ratio.
    func separated(from ink: Self, by minimum: Double) -> Self {
        guard contrast(with: ink) < minimum else { return self }
        let inkY = ink.luminance
        let lightMinimum = (inkY + 0.05) * minimum - 0.05
        let darkMaximum = (inkY + 0.05) / minimum - 0.05
        let pigment = OKLab(linearRGB)
        for step in 1...200 {
            let delta = Double(step) * 0.005
            if lightMinimum <= 1 {
                let lightness = pigment.lightness + delta
                if lightness >= 1 { return .white }
                let rgb = pigment.inGamut(at: lightness)
                if Self.luminance(of: rgb) >= lightMinimum { return Self.sRGB(rgb) }
            }
            if darkMaximum >= 0 {
                let lightness = pigment.lightness - delta
                if lightness <= 0 { return .black }
                let rgb = pigment.inGamut(at: lightness)
                if Self.luminance(of: rgb) <= darkMaximum { return Self.sRGB(rgb) }
            }
        }
        return ink.contrast(with: .white) > ink.contrast(with: .black) ? .white : .black
    }

    private static func sRGB(_ linear: SIMD3<Double>) -> Self {
        func encode(_ c: Double) -> Double {
            c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
        }
        return Self(red: encode(linear.x), green: encode(linear.y), blue: encode(linear.z))
    }

    /// Ottosson's linear sRGB ↔ OKLab matrices. Keeping (a, b) unchanged
    /// preserves OKLCH chroma and hue without a polar round trip.
    private struct OKLab: Sendable {
        let lightness, a, b: Double

        init(_ rgb: SIMD3<Double>) {
            let r = rgb.x, g = rgb.y, blue = rgb.z
            // Matrix rounding must never give neutral artwork a hue.
            if r == g && g == blue {
                lightness = cbrt(r)
                a = 0
                b = 0
                return
            }
            let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * blue)
            let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * blue)
            let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * blue)
            lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
            a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
            b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        }

        func inGamut(at lightness: Double) -> SIMD3<Double> {
            let neutral = SIMD3(repeating: lightness * lightness * lightness)
            guard a != 0 || b != 0 else { return neutral }
            func candidate(_ chromaScale: Double) -> SIMD3<Double> {
                let l = lightness + chromaScale * (0.3963377774 * a + 0.2158037573 * b)
                let m = lightness - chromaScale * (0.1055613458 * a + 0.0638541728 * b)
                let s = lightness - chromaScale * (0.0894841775 * a + 1.2914855480 * b)
                let x = l * l * l, y = m * m * m, z = s * s * s
                return SIMD3(4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z,
                            -1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z,
                            -0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z)
            }
            func fits(_ rgb: SIMD3<Double>) -> Bool {
                min(rgb.x, rgb.y, rgb.z) >= 0 && max(rgb.x, rgb.y, rgb.z) <= 1
            }

            // Start each step at the sampled chroma. Only bisect along the
            // same hue if that chroma would put a channel outside sRGB.
            let full = candidate(1)
            if fits(full) { return full }
            var low = 0.0, high = 1.0, best = neutral
            for _ in 0..<18 {
                let scale = (low + high) / 2
                let rgb = candidate(scale)
                if fits(rgb) { low = scale; best = rgb }
                else { high = scale }
            }
            return best
        }
    }

    func deepen(minimum: Double, against paper: Self) -> Self {
        adjusted(toward: .black, against: paper, minimum: minimum)
    }
}
