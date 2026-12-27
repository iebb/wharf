import SwiftUI
import UIKit

/// Only opaque, display-ready colours reach either text renderer. No background
/// blur, transparency or blend mode under a reading or an upcoming cue.
nonisolated struct LyricMVInks: Equatable, Sendable {
    typealias Pigment = LyricMVPalette.Swatch
    let colors: MVColors
    let highContrast: Bool
    let distinguish: Bool
    let theme: Int

    // Scene and beat describe the composition, not the material it is printed on.
    init(palette: LyricMVPalette, highContrast: Bool = false, scene _: LyricMVScene = .quiet,
         beat _: LyricMVBeat? = nil, distinguish: Bool = false, theme: Int = 1) {
        colors = MVColors(palette: palette, highContrast: highContrast)
        self.distinguish = distinguish || highContrast
        self.highContrast = highContrast
        self.theme = theme
    }

    var ground: Pigment { colors.ground }
    var deck: Pigment { colors.deck }
    // A second, still paper for styles built from bands, tiles and strips.
    // Keep the cover stock and the seven already-proofed illustrations intact.
    // All artwork in a given scene is between ground and t2 in every channel;
    // the text and active rails use that far endpoint as their proof surface.
    private var layered: Bool {
        switch theme {
        case 2, 3, 4, 6, 8, 9, 10, 11, 14, 16, 17, 21, 24:
            return ground != MVColors.navy && ground.red + ground.green + ground.blue < 1.5
        default: return false
        }
    }
    var t1: Pigment { layered ? colors.t2 : colors.t1 }
    var t2: Pigment { layered ? ground.mixed(with: .paperWhite, amount: 0.104) : colors.t2 }
    var ink: Pigment { colors.ink }
    var muted: Pigment { colors.muted }
    var sung: Pigment { colors.sung }
    var sig: Pigment { colors.sig }
    var onSig: Pigment { ground }
    var now: Pigment { sig }
    var accent: Pigment { sig }

    // Keep the older text and print renderers on the same stock too. Horizon
    // draws its own small sun inside the lyric illustration, never a second disc.
    var groundRole: MVColors.Ground { ground.isPale ? .paper : .night }
    var dark: Pigment { ground }
    var paper: Pigment { ink }
    var deep: Pigment { t1 }
    var mid: Pigment { t2 }
    var hot: Pigment { sig }
    var block: Bool { distinguish }
    var motif: Pigment { ground }
    var sun: LyricMVSun? { nil }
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
    let picture: UIImage

    nonisolated static func resolve(_ image: CGImage, orientation: UIImage.Orientation) async -> LyricMVPalette {
        await Task.detached(priority: .utility) {
            LyricMVPalette.sample(image, orientation: orientation)
        }.value
    }
}

/// One uninterrupted, opaque ground behind the lyrics, chrome and safe insets.
struct LyricMVBackdrop: View {
    let inks: LyricMVInks

    var body: some View {
        inks.ground.color
            .ignoresSafeArea()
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

    // Derived from the live environment, including changes while paused. Only
    // Poster consumers opt in; Classic retains the system Reduce Motion value.
    var posterReducedMotion: Bool { accessibilityReduceMotion || accessibilityDimFlashingLights }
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
        // Landscape Poster keeps 8 pt above its controls. Preserve the
        // bottom transport position, Classic and the independent fold deck.
        if poster && short && split == nil && bounds.width > bounds.height && !resting {
            let top = max(0, 8 - edge)
            chrome.origin.y += top
            chrome.size.height = max(0, chrome.height - top)
            page = chrome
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
