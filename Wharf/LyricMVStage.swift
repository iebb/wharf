import SwiftUI
import UIKit

/// Only opaque, display-ready colours reach either text renderer. No background
/// blur, transparency or blend mode under a reading or an upcoming cue.
nonisolated struct LyricMVInks: Equatable, Sendable {
    typealias Pigment = LyricMVPalette.Swatch
    enum Print: Equatable, Sendable { case solid, horizon, circle }
    let ground, ink, accent, muted, motif, deck: Pigment
    let sung, sig, onSig, now, t1, t2, dark, paper: Pigment
    let deep, mid, hot: Pigment
    let groundRole: MVColors.Ground
    let highContrast: Bool
    let print: Print
    let sun: LyricMVSun?
    let distinguish: Bool
    let block: Bool
    let theme: Int
    let beat: LyricMVBeat?

    init(palette: LyricMVPalette, highContrast: Bool = false, scene: LyricMVScene = .quiet,
         beat: LyricMVBeat? = nil, distinguish: Bool = false, theme: Int = 1) {
        self.distinguish = distinguish || highContrast
        self.highContrast = highContrast
        self.theme = theme
        self.beat = beat
        if theme != 1 {
            let colors = MVColors.resolve(palette, theme: theme, beat: beat, scene: scene, highContrast: highContrast)
            // Print themes own the entire word rectangle, not the controls.
            print = .solid
            sun = nil
            block = distinguish || highContrast
            ground = colors.ground
            motif = colors.ground
            deck = colors.deck
            ink = colors.ink
            accent = colors.ink
            muted = colors.muted
            sung = colors.sung
            sig = colors.sig
            onSig = colors.onSig
            now = colors.now
            t1 = colors.t1
            t2 = colors.t2
            dark = colors.dark
            paper = colors.paper
            deep = colors.deep
            mid = colors.mid
            hot = colors.hot
            groundRole = colors.groundRole
            return
        }
        let cool = (beat == .far && palette != .fallback && palette.field.saturationSpan >= 0.11) || beat == .page
        let noArt = palette == .fallback
        let base = noArt ? Pigment(red: 0.055, green: 0.165, blue: 0.278) : palette.base
        let fallbackBlue = Pigment(red: 0.471, green: 0.71, blue: 1)
        let spot = noArt ? fallbackBlue : palette.field
        let grey = !noArt && max(base.saturationSpan, spot.saturationSpan) < 0.11
        let stock = grey ? Pigment.paperWhite : (noArt ? Pigment(red: 0.96, green: 0.97, blue: 0.98) :
            Pigment(red: 0.96, green: 0.946, blue: 0.911))
        let bright = base.isPale ? base : stock
        let shade = grey ? Pigment.blackPoint : (base.isPale ? spot.mixed(with: .blackPoint, amount: 0.61) : base)
        let deep = shade.deepen(minimum: 9.0, against: bright)
        let minRatio = highContrast ? 7.0 : 4.6
        // Hold the jacket's hue through all four scenes. A single ink must
        // work on the stock, the spot and the fold, including between cues.
        let homeLight = switch scene {
        case .quiet: !base.isPale
        case .returnHit: base.isPale
        case .breath: true
        case .rush: false
        }
        let lightType = cool || homeLight
        let pen = lightType ? stock : deep
        let blaze = spot.separated(from: pen, by: minRatio)
        let sheet: Pigment = switch scene {
        case .quiet: cool ? palette.secondary.mixed(with: base, amount: 0.40) : base
        case .returnHit: base.isPale ? deep : stock
        case .rush: blaze
        case .breath: (noArt ? base : palette.secondary).mixed(with: deep, amount: 0.28)
        }
        let page = sheet.separated(from: pen, by: cool ? 8.5 : (scene == .breath ? max(6.6, minRatio) : minRatio))
        let form: Print = highContrast || cool || scene == .breath || scene == .rush ? .solid :
            (palette.compactSpot ? .circle : .horizon)
        let floor = page.mixed(with: lightType ? .blackPoint : .paperWhite, amount: 0.20)
        // Leave just one full-strength occurrence, including while paused.
        // Choose the resting ink first, then proof the artwork behind it. If the
        // stock cannot support two strengths, reverse the live word instead.
        let proof = min(page.contrast(with: pen), floor.contrast(with: pen))
        // In hush and wide only the large live letters overprint the sun.
        // Proof the original cover pigment against those letters, not against
        // the dimmed waiting ink; fine type gets its own cut at the edge.
        let local = form == .circle && scene == .quiet && (beat == .hush || beat == .wide)
        let disc = local ? spot.separated(from: pen, by: 3) : page
        let counter = local ? deep.separated(from: disc, by: 4.5) : deep
        let lineInk = page.contrast(with: disc) > pen.contrast(with: disc) ? page : pen
        sun = local ? LyricMVSun(center: palette.accentCenter, wide: beat == .wide,
                                 counter: counter, lineInk: lineInk) : nil
        let knockout = scene == .rush || scene == .returnHit || highContrast || distinguish || proof < 10.9
            || (local && counter.contrast(with: pen) < 2.4)
        var waiting = pen
        if !knockout {
            var low = 0.0, high = 1.0
            let target = max(4.55, proof / 2.45)
            for _ in 0..<12 {
                let mid = (low + high) / 2
                let candidate = pen.mixed(with: page, amount: mid)
                if min(candidate.contrast(with: page), candidate.contrast(with: floor)) >= target {
                    low = mid
                    waiting = candidate
                } else { high = mid }
            }
        }
        // A lighter/darker related pigment under the text avoids overprinting
        // two equal-luminance colours. The main spot remains pure on blaze.
        let shape = form == .solid || local ? page : blaze.separated(from: waiting, by: 4.5)
        ground = page
        ink = pen
        if local { motif = disc }
        else { motif = shape.contrast(with: pen) >= minRatio && shape.contrast(with: waiting) >= 4.5 ? shape : page }
        deck = floor
        print = form
        muted = waiting
        block = knockout
        accent = pen
        sung = waiting
        sig = pen
        onSig = page
        now = pen
        t1 = page.mixed(with: pen, amount: 0.09)
        t2 = page.mixed(with: pen, amount: 0.18)
        dark = deep
        paper = stock
        self.deep = deep
        mid = palette.secondary
        hot = blaze
        groundRole = lightType ? .night : .paper
    }
}

/// One path in the measured current-line rectangle, never in screen space.
/// A book spread translates the same circle into each page's coordinates.
nonisolated struct LyricMVSun: Equatable, Sendable {
    let center: CGPoint
    let wide: Bool
    let counter, lineInk: LyricMVPalette.Swatch

    func path(in bounds: CGRect, mirrored: Bool) -> CGPath {
        let path = CGMutablePath()
        // Even if the outer stack has no spacing, leave the upcoming line a
        // clear 12 pt. The height already excludes its actual reservation.
        let width = bounds.width, height = bounds.height - 12
        guard width > 0, height > 0 else { return path }
        let radius = wide ? min(width * 0.225, height * 0.47) : min(width * 0.42, height * 0.45)
        let fx = wide ? 0.5 : (mirrored ? 1 - center.x : center.x)
        let fy = wide ? 0.5 : 0.5 + (center.y - 0.5) * 0.4
        let point = CGPoint(x: bounds.minX + min(width - radius, max(radius, width * fx)),
                            y: bounds.minY + min(height - radius, max(radius, height * fy)))
        if wide {
            // The wide sun rises from a straight horizon (UIKit positive y down).
            path.addArc(center: point, radius: radius, startAngle: 5 * .pi / 6,
                        endAngle: 13 * .pi / 6, clockwise: false)
            path.closeSubpath()
        } else {
            path.addEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                       width: radius * 2, height: radius * 2))
        }
        return path
    }
}

/// A stable object identity, not a hash of a large image on every playhead tick.
struct PosterCoverKey: Equatable {
    let item: UUID
    let image: ObjectIdentifier?
    init(item: UUID, artwork: UIImage?) {
        self.item = item
        image = artwork.map(ObjectIdentifier.init)
    }
}

struct PosterCover {
    let key: PosterCoverKey
    let palette: LyricMVPalette

    nonisolated static func resolve(_ image: CGImage, orientation: UIImage.Orientation) async -> LyricMVPalette {
        await Task.detached(priority: .utility) {
            LyricMVPalette.sample(image, orientation: orientation)
        }.value
    }
}

/// Both surfaces have been contrast-tested against the type. Paint past
/// the safe insets, keeping the real division in the content coordinate space.
struct LyricMVBackdrop: View {
    let inks: LyricMVInks
    let center: CGPoint
    let mirrored: Bool
    let deck: CGFloat?
    let scene: LyricMVScene

    var body: some View {
        GeometryReader { bounds in
            let origin = bounds.frame(in: .global).origin
            let ends = bounds.safeAreaInsets
            let upper = deck ?? bounds.size.height
            let width = bounds.size.width
            let height = bounds.size.height
            let spread = max(ends.leading, ends.trailing, origin.x, origin.y, 96)
            Canvas { context, _ in
                context.translateBy(x: spread, y: spread)
                let full = CGRect(x: -spread, y: -spread, width: width + 2 * spread, height: height + 2 * spread)
                context.fill(Path(full), with: .color(inks.ground.color))
                let color = GraphicsContext.Shading.color(inks.motif.color)
                let x = mirrored ? 1 - center.x : center.x
                // Hush/wide print their sun together with the letters so the
                // colour change is cut at exactly the same physical edge.
                switch inks.sun == nil ? inks.print : .solid {
                case .solid: break
                case .horizon:
                    let level = upper * (scene == .returnHit ? 0.68 : 0.34 + 0.17 * center.y)
                    context.fill(Path(CGRect(x: -spread, y: -spread, width: full.width, height: level + spread)), with: color)
                case .circle:
                    let large = scene == .returnHit
                    let diameter = large ? min(width * 1.17, upper * 1.23) : min(width * 0.82, upper * 0.58)
                    let fx = large ? 0.5 : 0.5 + (x - 0.5) * 0.97
                    let fy = large ? 0.46 : 0.50 + (center.y - 0.5) * 0.4
                    let circle = CGRect(x: width * fx - diameter / 2, y: upper * fy - diameter / 2,
                                        width: diameter, height: diameter)
                    context.fill(Path(ellipseIn: circle), with: color)
                }
                if let deck {
                    let desk = CGRect(x: -spread, y: deck, width: full.width, height: height - deck + spread)
                    context.fill(Path(desk), with: .color(inks.deck.color))
                }
            }
            .padding(-spread)
        }
        .accessibilityHidden(true).allowsHitTesting(false)
        .transaction { $0.animation = nil }
    }
}

extension GeometryProxy {
    var lyricDivision: CGRect? {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *), let region = reservedRegions(kind: .division).first {
            let local = region.frame.intersection(CGRect(origin: .zero, size: size))
            if !local.isNull, !local.isEmpty { return local }
        }
        #endif
        return nil
    }
}

// The physical sides are for artwork only; keep the player's lyric hit
// targets, fallback reader and all words in the existing safe measure.
extension EnvironmentValues {
    @Entry var posterSideBleed: CGFloat = 0
}

/// Maintain three placement slots, even when the header and transport are absent.
/// Only actual reserved areas split the canvas, never a model or angle guess.
struct LyricMVPlacement: Layout {
    let split: CGRect?
    let resting: Bool
    let inset: CGFloat
    let short: Bool
    let poster: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let vertical = split.map { $0.height > $0.width } == true
        let edge: CGFloat = short ? 2 : 9
        let gap: CGFloat = short ? 4 : 12
        var frame = bounds.insetBy(dx: inset, dy: edge)
        if !poster, frame.width > 772 { frame = frame.insetBy(dx: (frame.width - 772) / 2, dy: 0) }
        var chrome = frame
        var page = frame
        if let split {
            if vertical {
                let left = max(0, split.minX - inset * 1.5)
                let right = max(0, bounds.width - split.maxX - inset * 1.5)
                // Stage across two readable panels or a single safe larger side.
                if min(left, right) >= 235, poster {
                    chrome.origin.x = bounds.minX + split.maxX + inset / 2
                    chrome.size.width = right
                } else {
                    if right > left { page.origin.x = bounds.minX + split.maxX + inset / 2 }
                    page.size.width = max(left, right)
                    chrome = page
                }
            } else {
                let top = max(0, split.minY - edge - 10)
                let bottom = max(0, bounds.height - split.maxY - edge - 10)
                if top > 130, bottom > 150 {
                    page.size.height = top
                    chrome.origin.y = bounds.minY + split.maxY + 10
                    chrome.size.height = bottom
                } else {
                    if bottom > top { page.origin.y = bounds.minY + split.maxY + 10 }
                    page.size.height = max(top, bottom)
                    chrome = page
                }
            }
        }
        let titleH = subviews[0].sizeThatFits(.init(width: chrome.width, height: nil)).height
        let width = min(720, chrome.width)
        let controlsH = subviews[2].sizeThatFits(.init(width: width, height: nil)).height
        let separateDeck = chrome.minY != page.minY
        if !separateDeck && !resting {
            page.origin.y += titleH + gap
            page.size.height = max(0, page.height - titleH - gap - controlsH - 2)
        }
        let free = max(0, chrome.height - titleH - controlsH)
        let headY = chrome.minY + (separateDeck ? min(32, free * 0.18) : 0)
        let transportY = separateDeck ? headY + titleH + min(62, free * 0.37) + controlsH : chrome.maxY
        subviews[0].place(at: CGPoint(x: chrome.midX, y: headY), anchor: .top,
                          proposal: .init(width: chrome.width, height: titleH))
        subviews[1].place(at: CGPoint(x: page.midX, y: page.midY), anchor: .center,
                          proposal: .init(width: page.width, height: page.height))
        subviews[2].place(at: CGPoint(x: chrome.midX, y: transportY), anchor: .bottom,
                          proposal: .init(width: width, height: controlsH))
    }
}
