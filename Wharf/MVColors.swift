/// One opaque stock from the header to the home indicator. Neither a theme
/// nor a point in the score can select a different surface or reverse the ink.
nonisolated struct MVColors: Equatable, Sendable {
    typealias Pigment = LyricMVPalette.Swatch
    enum Ground: Equatable, Sendable { case home, away, night, paper, hot, deep, mid }

    static let navy = Pigment(red: 16 / 255, green: 24 / 255, blue: 42 / 255) // #10182A
    static let neutralSignal = Pigment(red: 163 / 255, green: 215 / 255, blue: 1)
    let ground, t1, t2: Pigment
    var deck: Pigment { ground }
    let ink, muted, sung, sig: Pigment

    init(palette: LyricMVPalette, highContrast: Bool) {
        self = highContrast ? palette.increasedColors : palette.colors
    }

    // Resolve both settings at entry, never in a scene or a drawing tick.
    init(base: Pigment, accent: Pigment, highContrast: Bool) {
        let light = base.luminance > 0.22
        let type: Pigment = light ? .blackPoint : .paperWhite
        let stock: Pigment = light ? .paperWhite : .blackPoint

        // Preserve the sleeve's hue, not the extremes of white paper, black
        // borders or fluorescent pigments. Leave room for two opaque washes.
        let bounded = base == Self.navy ? base : base.fitted(to: light ? 0.79...0.98 : 0.085...0.26)
        let sheet = bounded.adjusted(toward: stock, against: type, minimum: 15)
        let detail = sheet.mixed(with: type, amount: light ? 0.043 : 0.060)
        ground = sheet
        t1 = sheet.mixed(with: detail, amount: 0.5)
        t2 = detail

        // Every channel of every wash, including a partially covered edge,
        // lies between sheet and detail. Detail is therefore the worst case
        // for all four inks, in *both* directions. Allow for 8-bit rounding.
        func proof(_ color: Pigment) -> Pigment {
            color.adjusted(toward: type, against: detail, minimum: highContrast ? 7.3 : 5.85)
        }
        ink = highContrast ? type : (light ? .dark : Pigment(red: 245 / 255, green: 247 / 255, blue: 252 / 255))
        muted = proof(type.mixed(with: sheet, amount: highContrast ? 0.07 : 0.22))
        sung = proof(type.mixed(with: sheet, amount: highContrast ? 0.14 : 0.32))

        // Keep warm marks warm without a saturated red reversal. A neutral
        // cover has no reliable hue; use the same quiet signal as no cover.
        let spot = accent.saturationSpan < 0.06 ? Self.neutralSignal : accent
        let signal = spot.fitted(to: light ? 0.20...0.48 : 0.635...1.00)
        sig = proof(highContrast ? signal.mixed(with: type, amount: 0.22) : signal)
    }
}

private extension LyricMVPalette.Swatch {
    /// Fit the three channels together. Independent clipping would turn a
    /// dark coral into grey on a dark sheet (or a pale blue into grey on paper).
    func fitted(to range: ClosedRange<Double>) -> Self {
        let low = min(red, green, blue), high = max(red, green, blue)
        if range.contains(low) && range.contains(high) { return self }
        let room = range.upperBound - range.lowerBound
        let scale = room / max(room, high - low)
        let start = min(max(range.lowerBound, low), range.upperBound - (high - low) * scale)
        return Self(red: start + (red - low) * scale,
                    green: start + (green - low) * scale,
                    blue: start + (blue - low) * scale)
    }
}
