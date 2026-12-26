import Synchronization

/// The print themes share five grounds. A line chooses one; playback time never
/// enters the palette, even while the current word's mark is moving.
nonisolated struct MVColors: Sendable {
    typealias Pigment = LyricMVPalette.Swatch
    let ground, deck, ink, muted, sung, sig, onSig, now, t1, t2, dark, paper: Pigment

    let deep, mid, hot: Pigment
    let groundRole: Ground
    enum Ground: Equatable, Sendable { case home, away, night, paper, hot, deep, mid }

    // Columns match the printed score, not the declaration order of LyricMVBeat.
    private static let score: [[Ground]] = [
        // hush   wide    far     rush    call    steps   page    return
        [.home,  .home,  .deep,  .hot,   .hot,   .mid,   .deep,  .away],  //  2 Trail
        [.home,  .home,  .deep,  .hot,   .hot,   .mid,   .deep,  .away],  //  3 Mosaic
        [.home,  .home,  .deep,  .hot,   .hot,   .mid,   .deep,  .away],  //  4 Tape
        [.paper, .paper, .paper, .paper, .hot,   .paper, .paper, .night], //  5 Manuscript
        [.home,  .home,  .deep,  .paper, .night, .mid,   .deep,  .paper], //  6 Stairs
        [.home,  .home,  .deep,  .night, .paper, .mid,   .deep,  .paper], //  7 Hill
        [.night, .night, .night, .deep,  .night, .mid,   .night, .hot],   //  8 Spotlight
        [.home,  .home,  .deep,  .hot,   .hot,   .mid,   .deep,  .away],  //  9 Skyline
        [.deep,  .home,  .mid,   .hot,   .mid,   .hot,   .deep,  .away],  // 10 Paper
        [.home,  .deep,  .home,  .hot,   .deep,  .mid,   .home,  .hot],   // 11 Noren
        [.night, .night, .deep,  .hot,   .night, .deep,  .night, .paper], // 12 Pixel
        [.paper, .paper, .paper, .hot,   .paper, .paper, .paper, .paper], // 13 Front Page
        [.home,  .home,  .deep,  .mid,   .paper, .night, .deep,  .paper], // 14 Tide
        [.hot,   .home,  .away,  .hot,   .home,  .away,  .home,  .hot],   // 15 Weight
        [.paper, .home,  .mid,   .deep,  .hot,   .hot,   .deep,  .night], // 16 Beads
        [.night, .night, .deep,  .night, .deep,  .mid,   .night, .paper], // 17 Piano Roll
        [.hot,   .home,  .mid,   .home,  .hot,   .deep,  .mid,   .hot],   // 18 Road
        [.home,  .deep,  .away,  .home,  .mid,   .away,  .home,  .deep],  // 19 Sleeve
        [.home,  .home,  .deep,  .night, .paper, .mid,   .deep,  .paper], // 20 Blinds
        [.paper, .paper, .paper, .night, .paper, .paper, .paper, .night], // 21 Window
        [.hot,   .hot,   .paper, .hot,   .paper, .deep,  .paper, .night], // 22 Matchbox
        [.paper, .paper, .deep,  .paper, .paper, .night, .deep,  .hot],   // 23 Route
        [.paper, .paper, .paper, .paper, .paper, .paper, .paper, .paper]  // 24 Panels
    ]

    private static func column(beat: LyricMVBeat?, scene: LyricMVScene) -> Int {
        switch beat {
        case .hush: 0
        case .wide: 1
        case .far: 2
        case .rush: 3
        case .call: 4
        case .steps: 5
        case .page: 6
        case .returnHit: 7
        case nil:
            switch scene {
            case .quiet: 0
            case .rush: 3
            case .breath: 5
            case .returnHit: 7
            }
        }
    }

    private struct Key: Equatable, Sendable {
        let palette: LyricMVPalette
        let theme: Int
        let ground: Ground
        let highContrast: Bool
    }

    // Keep the five roles plus room for a transition. Only small swatches are
    // retained, never the cover, and gamut searches stay off the 60 Hz path.
    private static let recent = Mutex([(Key, MVColors)]())

    static func resolve(_ palette: LyricMVPalette, theme: Int, beat: LyricMVBeat?,
                        scene: LyricMVScene, highContrast: Bool) -> Self {
        let row = (2...24).contains(theme) ? theme - 2 : 0
        let role = score[row][column(beat: beat, scene: scene)]
        let key = Key(palette: palette, theme: theme, ground: role, highContrast: highContrast)
        if let hit = recent.withLock({ entries in entries.first { $0.0 == key }?.1 }) { return hit }
        let value = Self(key)
        recent.withLock { entries in
            if entries.count == 8 { entries.removeFirst() }
            entries.append((key, value))
        }
        return value
    }

    private init(_ key: Key) {
        let cover = Cover(key.palette)
        let role: Ground = switch key.ground {
        case .home: cover.lightHome ? .paper : .night
        case .away: cover.lightHome ? .night : .paper
        default: key.ground
        }
        let high = key.highContrast
        let minimum = high ? 7.0 : 4.6
        let hot = cover.vivid.separated(from: cover.dark, by: minimum)
        let background: Pigment = switch role {
        case .night: cover.dark
        case .paper: cover.light.separated(from: cover.dark, by: minimum)
        case .hot: hot
        case .deep: cover.deep.separated(from: cover.paper, by: 8.5)
        case .mid: cover.mid.separated(from: cover.paper, by: high ? 7 : 5.6)
        case .home, .away: cover.dark // resolved above
        }
        let lightInk = role != .hot && role != .paper
        let pen = lightInk ? cover.paper : cover.dark
        groundRole = role
        // A plate is an ink taken from this jacket, not a gray mixed from
        // the text. Keep the same separated colors when used as a ground.
        deep = cover.deep.separated(from: cover.paper, by: 8.5)
        mid = cover.mid.separated(from: cover.paper, by: high ? 7 : 5.6)
        self.hot = hot
        ground = background
        deck = background.mixed(with: lightInk ? .blackPoint : .paperWhite, amount: 0.20)
        ink = pen
        dark = cover.dark
        paper = cover.paper
        sig = role == .hot ? cover.dark : hot
        onSig = role == .hot ? hot : cover.dark

        // A middle secondary can be just 5.6:1 before the tint goes on. Keep
        // the tint under printed words within the range of the full ink.
        func tint(_ amount: Double) -> Pigment {
            let tone = background.mixed(with: role == .hot ? cover.light : pen, amount: amount)
            return tone.separated(from: pen, by: high ? 7 : 4.5)
        }
        let first = tint(role == .hot ? 0.14 : 0.09)
        let second = tint(role == .hot ? 0.28 : 0.18)
        t1 = first
        t2 = second
        let target = role == .paper ? 3.0 : 4.5
        let live = (role == .hot ? cover.dark : cover.vivid).separated(from: role == .paper ? first : second, by: target)
        now = high || live.contrast(with: background) < target ? pen : live

        func quiet(on surface: Pigment, minimum: Double) -> Pigment {
            guard !high else { return pen }
            var last = pen
            for step in 1...31 {
                let mark = pen.mixed(with: surface, amount: Double(step) * 0.02)
                guard mark.contrast(with: surface) >= minimum,
                      mark.contrast(with: background) >= minimum else { break }
                last = mark
            }
            return last
        }
        // Proof words against the plate they sit on, not the clear margin.
        let waitSurface: Pigment = switch key.theme {
        case 7, 17: second
        case 8, 15: first
        default: background
        }
        let sungSurface: Pigment = switch key.theme {
        case 2, 5, 7, 17: second
        default: background
        }
        muted = quiet(on: waitSurface, minimum: 4.5)
        sung = quiet(on: sungSurface, minimum: 5.6)
    }

    private struct Cover: Sendable {
        let lightHome: Bool
        let dark, paper, light, vivid, deep, mid: Pigment

        init(_ palette: LyricMVPalette) {
            if palette == .fallback {
                lightHome = false
                dark = Pigment(red: 14 / 255, green: 42 / 255, blue: 71 / 255)
                paper = Pigment(red: 245 / 255, green: 247 / 255, blue: 250 / 255)
                light = Pigment(red: 233 / 255, green: 241 / 255, blue: 254 / 255)
                vivid = Pigment(red: 120 / 255, green: 181 / 255, blue: 1)
                deep = Pigment(red: 27 / 255, green: 70 / 255, blue: 108 / 255)
                mid = Pigment(red: 51 / 255, green: 101 / 255, blue: 140 / 255)
                return
            }

            // The sampler's base is separated from either white or black by 8:1.
            lightHome = palette.base.contrast(with: .blackPoint) >= 8
            let grey = max(palette.base.saturationSpan, palette.field.saturationSpan) < 0.11
            func tone(_ color: Pigment) -> Pigment {
                guard grey, color.saturationSpan > 0 else { return color }
                let level = 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue
                return Pigment(red: level, green: level, blue: level)
            }
            func darker(_ a: Pigment, _ b: Pigment) -> Bool {
                a.contrast(with: .blackPoint) < b.contrast(with: .blackPoint)
            }
            // Use the uncapped field for the mark. Do not introduce a warm paper
            // fallback into a monochrome print, even for a single-tone cover.
            let spot = tone(grey ? palette.accent : palette.field)
            let secondary = palette.swatches.dropFirst().map(tone).sorted(by: darker)
            let tones = [tone(palette.base), spot] + secondary
            let brightest = tones.max(by: darker) ?? .paperWhite
            let darkest = tones.min(by: darker) ?? .blackPoint
            let fallback = grey ? Pigment.paperWhite : Pigment(red: 244 / 255, green: 241 / 255, blue: 233 / 255)
            let pale = brightest.saturationSpan < 0.3
            let brightness = brightest.contrast(with: .blackPoint)
            let stock = pale && brightness >= 14 ? brightest : fallback
            paper = stock
            light = lightHome || (pale && brightness >= 12) ? brightest : stock
            // The darkest sampled secondary can also be the accent page's
            // dark mark. Reserve distinct lightness levels for the other two
            // plates, preserving the jacket hue, including a neutral jacket.
            let key = darkest.separated(from: stock, by: 13.5)
            dark = key
            vivid = spot
            func plate(_ pigment: Pigment, after lower: Pigment, limit: Double) -> Pigment {
                let initial = pigment.separated(from: stock, by: limit)
                let goal = min(stock.contrast(with: lower) / limit, 1.50)
                if initial.contrast(with: lower) >= goal && darker(lower, initial) { return initial }
                var l = 0.0, r = 1.0
                for _ in 0..<14 {
                    let t = (l + r) / 2
                    let c = initial.mixed(with: stock, amount: t)
                    if darker(lower, c), c.contrast(with: lower) >= goal { r = t }
                    else { l = t }
                }
                return initial.mixed(with: stock, amount: r).separated(from: stock, by: limit)
            }
            let first = plate(secondary.first ?? darkest, after: key, limit: 8.5)
            deep = first
            mid = plate(secondary.last ?? spot, after: first, limit: 5.6)
        }
    }
}
