import UIKit

/// One pass, in the local word rectangle. The full line is resolved before either
/// half of a fold is drawn. Nothing in a composition can advance the player.
@MainActor struct MVPrint {
    let cg: CGContext
    let bounds: CGRect
    let artBounds: CGRect
    var edge: FoldEdge?
    // A continuous mosaic needs one pitch even when the two page widths
    // select different arrangements of lettering.
    var bookTile: (pitch: CGFloat, leading: Bool, facingWide: Bool)?
    let deep, mid, hot: UIColor
    let groundRole: MVColors.Ground
    let lineIndex: Int
    let words: [MVPrintWord]
    let theme: Int
    let verticalScript: Bool
    let reduced, whole, highContrast: Bool
    let active: Int?
    let elapsed, progress: CGFloat
    let picture: UIImage?
    let amp: CGFloat
    let ground, ink, quiet, sung, sig, onSig, now, t1, t2, dark, paper: UIColor

    var w: CGFloat { bounds.width }
    var h: CGFloat { bounds.height }
    var short: CGFloat { min(w, h) }

    init(cg: CGContext, size: CGSize, words: [MVPrintWord], japanese: Bool, frame: PosterFrame,
         active: Int?, at time: Double, still: Bool, art: CGRect? = nil) {
        self.cg = cg
        self.bounds = CGRect(origin: .zero, size: size)
        self.artBounds = art ?? CGRect(origin: .zero, size: size)
        self.words = words
        self.theme = frame.direction.theme
        self.verticalScript = japanese
        self.reduced = still
        let pop = frame.cue.pop
        self.whole = pop != nil && pop?.range == nil
        self.active = active
        if let pop, active != nil {
            let delta = pop.elapsed(at: time)
            elapsed = still ? 1 : CGFloat(delta)
            progress = still ? 1 : CGFloat(min(1, delta / max(0.001, pop.duration ?? 1)))
        } else {
            elapsed = 0
            progress = 0
        }
        let colors = frame.inks
        highContrast = colors.highContrast
        picture = colors.highContrast ? nil : frame.picture
        switch frame.direction.beat {
        case .hush: amp = 0.8
        case .wide: amp = 0.92
        case .far: amp = 0.84
        case .call: amp = 0.95
        default: amp = 1
        }
        lineIndex = frame.cue.lineIndex
        groundRole = colors.groundRole
        deep = colors.deep.uiColor
        mid = colors.mid.uiColor
        hot = colors.hot.uiColor
        ground = colors.ground.uiColor
        ink = colors.ink.uiColor
        quiet = colors.muted.uiColor
        sung = colors.sung.uiColor
        sig = colors.sig.uiColor
        onSig = colors.onSig.uiColor
        now = colors.now.uiColor
        t1 = colors.t1.uiColor
        t2 = colors.t2.uiColor
        dark = colors.dark.uiColor
        paper = colors.paper.uiColor
    }

    func render() {
        guard !words.isEmpty, w > 1, h > 1 else { return }
        scoped {
            cg.clip(to: artBounds)
            fill(artBounds, ground)
            switch theme {
            case 2: trail()
            case 3: mosaic()
            case 4: tape()
            case 5: manuscript()
            case 6: stairs()
            case 7: hill()
            case 8: spotlight()
            case 9: skyline()
            case 10: paperCuts()
            case 11: noren()
            case 12: pixel()
            case 13: frontPage()
            case 14: tide()
            case 15: weight()
            case 16: beads()
            case 17: piano()
            case 18: road()
            case 19: sleeve()
            case 20: blinds()
            case 21: window()
            case 22: matchbox()
            case 23: route()
            case 24: panels()
            default: plain()
            }
        }
    }

    /// Ordered background bands at a facing page edge, in local coordinates.
    /// No glyphs, reading rails, stations or active marks are recorded here.
    @MainActor final class FoldEdge {
        let x: CGFloat
        let transform: CGAffineTransform
        private typealias Band = (color: UIColor, top: CGFloat, slope: CGFloat, bottom: CGFloat?)
        private var bands = [Band]()

        init(x: CGFloat, transform: CGAffineTransform) {
            self.x = x
            self.transform = transform
        }

        func add(_ color: UIColor, top: CGFloat, slope: CGFloat = 0, bottom: CGFloat? = nil) {
            bands.append((color, top, slope, bottom))
        }

        func join(_ other: FoldEdge, in cg: CGContext, fold: CGRect, ground: UIColor) {
            cg.saveGState()
            defer { cg.restoreGState() }
            // A fold can end halfway through a physical pixel. Two adjacent
            // antialiased clips then leave a vertical hairline of ground.
            // Cover both boundary pixels without moving the words or waves.
            let pixels = fold.applying(cg.ctm).integral.applying(cg.ctm.inverted())
            let fold = CGRect(x: pixels.minX, y: fold.minY, width: pixels.width, height: fold.height)
            cg.clip(to: fold)
            cg.setFillColor(ground.cgColor)
            cg.fill(fold)
            // Match both tangents. Extra rows on either page run out below
            // the stage rather than starting a vertical stripe at the crease.
            let l = fold.minX, r = fold.maxX, d = fold.width / 3, h = fold.maxY
            let absent: Band = (ground, h, 0, nil)
            for i in 0..<max(bands.count, other.bands.count) {
                let a = i < bands.count ? bands[i] : absent
                let b = i < other.bands.count ? other.bands[i] : absent
                let dy = d * a.slope, dz = d * b.slope
                cg.beginPath()
                cg.move(to: CGPoint(x: l, y: a.top))
                cg.addCurve(to: CGPoint(x: r, y: b.top), control1: CGPoint(x: l + d, y: a.top + dy),
                            control2: CGPoint(x: r - d, y: b.top - dz))
                cg.addLine(to: CGPoint(x: r, y: b.bottom ?? h))
                cg.addCurve(to: CGPoint(x: l, y: a.bottom ?? h), control1: CGPoint(x: r - d, y: b.bottom.map { $0 - dz } ?? h),
                            control2: CGPoint(x: l + d, y: a.bottom.map { $0 + dy } ?? h))
                cg.closePath()
                cg.setFillColor((i < bands.count ? a : b).color.cgColor)
                cg.fillPath()
            }
        }
    }

    /// Continue an outside tile to its page edge without rescaling its letters.
    func toSides(_ rect: CGRect) -> CGRect {
        let left = rect.minX <= 0.01 ? min(rect.minX, artBounds.minX) : rect.minX
        let right = rect.maxX >= w - 0.01 ? max(rect.maxX, artBounds.maxX) : rect.maxX
        return CGRect(x: left, y: rect.minY, width: right - left, height: rect.height)
    }

    /// Adjust the ink, never the color of a neighboring shape.
    func legible(_ color: UIColor, on surface: UIColor, minimum: Double) -> UIColor {
        func sample(_ ink: UIColor) -> LyricMVPalette.Swatch {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            ink.getRed(&r, green: &g, blue: &b, alpha: nil)
            return .init(red: Double(r), green: Double(g), blue: Double(b))
        }
        return sample(color).separated(from: sample(surface), by: highContrast ? max(7, minimum) : minimum).uiColor
    }

    func seed(_ index: Int) -> CGFloat {
        let n = sin(Double(index) * 127.1 + 311.7) * 43758.5453
        return CGFloat(n - floor(n))
    }

    func phase(_ seconds: CGFloat) -> CGFloat {
        if reduced || seconds <= 0 { return 1 }
        let u = min(1, max(0, elapsed / seconds))
        return u * u * (3 - 2 * u)
    }

    func scoped(_ actions: () -> Void) {
        cg.saveGState()
        actions()
        cg.restoreGState()
    }

    func fill(_ rect: CGRect, _ color: UIColor, radius: CGFloat = 0) {
        guard !rect.isEmpty else { return }
        if let edge, rect != artBounds {
            if theme == 4, rect.width > artBounds.width { // Rotated tape, not its live patch.
                let t = cg.ctm.concatenating(edge.transform.inverted())
                let slope = t.b / t.a
                func y(_ v: CGFloat) -> CGFloat { t.d * v + t.ty + (edge.x - t.c * v - t.tx) * slope }
                edge.add(color, top: y(rect.minY), slope: slope, bottom: y(rect.maxY))
            } else if theme == 20 { // Slats may be cropped by the circular sun.
                let radius = rect.width / 2, dx = edge.x - rect.midX
                let span = rect.width > artBounds.width ? sqrt(max(0, radius * radius - dx * dx)) : h
                func y(_ v: CGFloat) -> CGFloat { min(h / 2 + span, max(h / 2 - span, v)) }
                edge.add(color, top: y(rect.minY), bottom: y(rect.maxY))
            }
        }
        cg.setFillColor(color.cgColor)
        if radius > 0 {
            let r = min(radius, rect.height / 2, rect.width / 2)
            cg.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
            cg.fillPath()
        } else { cg.fill(rect) }
    }

    func oval(_ rect: CGRect, _ color: UIColor) {
        cg.setFillColor(color.cgColor)
        cg.fillEllipse(in: rect)
    }

    func polygon(_ vertices: [CGPoint], _ color: UIColor) {
        guard vertices.count > 2 else { return }
        cg.setFillColor(color.cgColor)
        cg.beginPath()
        cg.addLines(between: vertices)
        cg.closePath()
        cg.fillPath()
    }

    func line(_ vertices: [CGPoint], _ color: UIColor, _ thickness: CGFloat) {
        guard vertices.count > 1, thickness > 0 else { return }
        if let edge, theme == 23 { // Route's two tracks, never the station plates.
            let y = vertices[edge.x == 0 ? 0 : vertices.count - 1].y
            edge.add(color, top: y - thickness / 2, bottom: y + thickness / 2)
        }
        cg.setStrokeColor(color.cgColor)
        cg.setLineWidth(thickness)
        cg.beginPath()
        cg.addLines(between: vertices)
        cg.strokePath()
    }

    func color(_ index: Int) -> UIColor {
        if whole || active == index { return ink }
        return words[index].past ? sung : quiet
    }

    func plain() {
        let inner = bounds.insetBy(dx: short * 0.03, dy: short * 0.04)
        let groups = rows(in: inner, space: 0.17)
        let boxes = fit(groups, in: inner, space: 0.17)
        for i in words.indices {
            let pad = min(short * 0.02, boxes[i].height * 0.05)
            if active == i { fill(boxes[i].insetBy(dx: -pad, dy: -pad), sig) }
            draw(i, in: boxes[i], color: active == i ? onSig : color(i))
        }
    }
}
