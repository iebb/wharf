import UIKit

@MainActor extension PosterPairDrawing {
    private var cropScale: CGFloat {
        !layout.book && layout.size.width <= 1.15 * layout.size.height ? layout.pictureScale : 1
    }

    func coverArt(_ cg: CGContext, bounds: CGRect, time: Double, cut _: CGFloat = 1) {
        illustratedScene(cg, bounds: bounds, time: time) { art in
            switch theme {
            case 13:
                if let rect = layout.pictureRect { art.frontPage(picture, in: rect, scale: cropScale) }
            case 19:
                if let rect = layout.pictureRect { art.cover(picture, in: rect, scale: cropScale) }
            case 20: art.blinds()
            case 21: art.window()
            default: break
            }
        }
    }

    // Vertical Front Page uses the same locked picture and masthead.
    func coverPlate(_ cg: CGContext, in rect: CGRect, time _: Double = 0) {
        PosterSceneArt(cg, bounds: rect, inks: inks).frontPage(picture, in: rect, scale: cropScale)
    }
}

private extension PosterSceneArt {
    func frontPage(_ picture: UIImage?, in frame: CGRect, scale: CGFloat) {
        guard !frame.isEmpty else { return }
        let unit = min(frame.width, frame.height) * 0.025
        cg.setFillColor(detail)
        cg.fill(CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 1.5 * unit))
        cg.fill(CGRect(x: frame.minX, y: frame.minY + 2.5 * unit, width: frame.width, height: 0.5 * unit))
        cover(picture, in: frame.divided(atDistance: 5 * unit, from: .minYEdge).remainder, scale: scale)
    }

    // The player supplies a prepared still. Only the reserved plate determines
    // the aspect-fill transform; neither line, phase nor clock enters the crop.
    func cover(_ picture: UIImage?, in frame: CGRect, scale: CGFloat) {
        guard !frame.isEmpty else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: frame)
        if let picture, picture.size.width > 0, picture.size.height > 0 {
            // Keep the lower edge of the normal portrait crop when reclaiming
            // some of its height for larger type. Do not pan the picture when
            // a different word is selected or its highlight advances.
            let originalHeight = frame.height / (2 - scale)
            let zoom = max(frame.width / picture.size.width, originalHeight / picture.size.height)
            let w = picture.size.width * zoom, h = picture.size.height * zoom
            let bottom = frame.maxY + (h - originalHeight) * 0.5
            UIGraphicsPushContext(cg)
            picture.draw(in: CGRect(x: frame.midX - w / 2, y: bottom - h, width: w, height: h))
            UIGraphicsPopContext()
            return
        }

        let size = min(frame.height, frame.width) * 0.88
        let spindle = CGPoint(x: frame.midX, y: frame.midY)
        disc(wash, at: spindle, radius: size * 0.48)
        cg.setStrokeColor(detail)
        cg.setLineWidth(size * 0.012)
        for fraction: CGFloat in [0.33, 0.39, 0.42] {
            let r = size * fraction
            cg.strokeEllipse(in: CGRect(x: spindle.x - r, y: spindle.y - r, width: 2 * r, height: 2 * r))
        }
        disc(detail, at: spindle, radius: size * 0.16)
        disc(ground, at: spindle, radius: size * 0.022)
    }

    func blinds() {
        let radius = short * 0.34, center = point(0.65, 0.42)
        let circle = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        cg.addEllipse(in: circle)
        cg.clip()
        let pitch = circle.height / 8
        cg.setFillColor(wash)
        for i in 0..<8 {
            let y = circle.minY + CGFloat(i) * pitch
            cg.fill(CGRect(x: circle.minX, y: y, width: circle.width, height: pitch * (0.78 - 0.05 * CGFloat(i))))
        }
    }

    func window() {
        // Two uninterrupted slanted panes, not a light box for each word.
        for x: CGFloat in [0.12, 0.29] {
            cg.setFillColor(detail)
            cg.fill(rect(x, 0.12, 0.15, 0.22))
            polygon(wash, point(x, 0.35), point(x + 0.15, 0.35),
                    point(x + 0.53, 0.96), point(x + 0.38, 0.96))
        }
    }
}
