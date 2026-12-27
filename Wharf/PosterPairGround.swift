import CoreGraphics

extension PosterPairLayout {
    /// Distances are in em, except for the fractional page inset and the
    /// short-side cap. Alignment advances across *both* lines, even in a book.
    struct Style {
        let theme: Int
        let lead, mid, pad, gap, inset, cap, ay: CGFloat
        let align: [CGFloat]
        var route: Bool { theme == 23 }

        private init(_ theme: Int, lead: CGFloat = 0.30, mid: CGFloat = 0.62,
                     pad: CGFloat = 0, gap: CGFloat = 0, inset: CGFloat = 0,
                     cap: CGFloat = 0.27, ay: CGFloat = 0.5, align: [CGFloat] = [0]) {
            self.theme = theme
            self.lead = lead
            self.mid = mid
            self.pad = pad
            self.gap = gap
            self.inset = inset
            self.cap = cap
            self.ay = ay
            self.align = align
        }

        init(route: Bool) { self.init(theme: route ? 23 : 14) }

        init(theme: Int, scale: CGFloat = 1) {
            switch theme {
            case 2: self.init(2, lead: 0.52, mid: 0.80, pad: 0.10, align: [0, 1])
            case 3: self.init(3, lead: 0.50, mid: 0.70, pad: 0.20)
            case 4: self.init(4, lead: 0.72, mid: 0.95, pad: 0.08, inset: 0.03, align: [0.12, 0.8, 0.3])
            case 5: self.init(5, lead: 0.55, mid: 0.55)
            case 6: self.init(6, lead: 0.50, mid: 0.72)
            case 7: self.init(7, lead: 0.50, mid: 0.80, align: [0.5])
            case 8: self.init(8, lead: 0.50, mid: 0.80, pad: 0.11, cap: 0.30, align: [0.5])
            case 9: self.init(9, lead: 0.95, mid: 1.05, pad: 0.14, cap: 0.30, ay: 0.8)
            case 10: self.init(10, lead: 0.52, mid: 0.80, pad: 0.20, gap: 0.10, align: [0.3, 0.7, 0.45])
            case 11: self.init(11, lead: 0.95, mid: 1.05, pad: 0.22, gap: 0.12, align: [0, 0.5, 1])
            // Let larger letters use the extra leading, not the Pixel outline pad.
            case 12: self.init(12, lead: 0.40 / scale, mid: 0.70 / scale, pad: 0.06)
            case 13: self.init(13, lead: 0.42, mid: 0.72, pad: 0.12)
            case 14: self.init(14, lead: 0.72, mid: 0.95, pad: 0.12, inset: 0.02, align: [0.15, 0.8, 0.4])
            case 15: self.init(15, lead: 0.26, mid: 0.70, cap: 0.30)
            case 16: self.init(16, lead: 0.50, mid: 0.78, pad: 0.34, gap: 0.14, align: [0.2, 0.8, 0.4])
            case 17: self.init(17, lead: 0.50, mid: 0.75, pad: 0.13, gap: 0.06)
            // Leave room for the two curved corners of the leaf, including
            // on consecutive Japanese bases without an intervening space.
            case 18: self.init(18, lead: 0.50, mid: 0.85, pad: 0.15)
            case 19: self.init(19, lead: 0.56 / scale, mid: 0.85 / scale)
            case 20: self.init(20, lead: 0.42, mid: 0.72, align: [0, 1])
            case 21: self.init(21, lead: 0.50, mid: 0.78, pad: 0.12)
            case 22: self.init(22, lead: 0.50, mid: 1.10, align: [0.5])
            case 23:
                // Leave a return rail between the sign below and the light above.
                self.init(23, lead: max(0.66, 0.80 / scale), mid: max(0.72, 1 / scale),
                          pad: 0.28, gap: 0.30, inset: 0.02, align: [0.1, 0.85, 0.3])
            case 24: self.init(24, lead: 0.70, mid: 0.85, pad: 0.30)
            default: self.init(1, mid: 1.15)
            }
        }

        func alignment(_ index: Int, of count: Int) -> CGFloat {
            if theme == 6 { return count < 2 ? 0 : CGFloat(index) / CGFloat(count - 1) }
            return align[index % align.count]
        }

        // Only the outside edges need this clearance. Do not add it to lead,
        // mid or an existing inset: the zone can end at the edge of the words.
        var top: CGFloat {
            switch theme {
            case 2, 4, 10, 18: 0.20
            case 9: 0.14
            case 11: 0.42
            case 14: 0.23
            case 16: 0.16
            case 17: 0.13
            case 19: 0.17
            case 21: 0.15
            case 23: 0.19
            case 24: 0.22
            default: 0.10
            }
        }

        var bottom: CGFloat {
            switch theme {
            case 1: 0.50
            case 2, 4, 10, 18: 0.20
            case 6: 0.33
            case 7: 0.19
            case 11: 0.52
            case 14, 22: 0.28
            case 19: 0.18
            case 23: 0.25
            case 24: 0.22
            default: 0.16
            }
        }
    }

    /// A physical pane keeps its own tap area and artwork zone. Only the type
    /// box is reduced by editorial gutters, a bend or a frame.
    struct Panel {
        let target, zone: CGRect
        var box: CGRect
        var hillRadius: CGFloat?
        var matchbox: CGRect?

        init(target: CGRect, zone: CGRect, style: Style, book: Bool) {
            self.target = target
            self.zone = zone
            box = target.insetBy(dx: target.width * style.inset, dy: target.height * style.inset)
            if style.theme == 7 {
                let radius = box.width * 1.6 + box.height * 0.6
                hillRadius = radius
                let drop = radius - (radius * radius - box.width * box.width / 4).squareRoot()
                box = box.insetBy(dx: book ? 23 : 14, dy: 0)
                box.size.height -= drop
            } else if style.theme == 22 {
                let frame = box.insetBy(dx: -14, dy: -8).intersection(zone.insetBy(dx: 6, dy: 4))
                matchbox = frame
                let p = min(frame.width, frame.height) * 0.085
                box = frame.insetBy(dx: p, dy: p).intersection(target)
            }
        }
    }

    struct Ground {
        let main: Panel
        let other: Panel?
        let picture: CGRect?

        init(size: CGSize, panes: LyricMVPanes?, bleed: CGFloat, style: Style, artworkScale: CGFloat,
             short: CGFloat, vertical: Bool) {
            let outer = CGRect(origin: .zero, size: size)
            let zone = outer.insetBy(dx: -bleed, dy: 0)
            let wide = size.width > size.height * 1.15
            var a: Panel, b: Panel?
            if let panes {
                let left = CGRect(x: 0, y: 0, width: panes.left, height: size.height)
                let right = CGRect(x: size.width - panes.right, y: 0, width: panes.right, height: size.height)
                let split = (left.maxX + right.minX) / 2
                let (lz, rz) = zone.divided(atDistance: split - zone.minX, from: .minXEdge)
                let l = Panel(target: left, zone: lz, style: style, book: true)
                let r = Panel(target: right, zone: rz, style: style, book: true)
                a = vertical ? r : l
                b = vertical ? l : r
            } else {
                a = Panel(target: outer, zone: zone, style: style, book: false)
                b = nil
            }
            let box = a.box
            // From full size at 1× to half the reservation at 1.5×. Beside
            // the words it is the width, not the height, that buys more type.
            let plate = 2 - artworkScale
            switch style.theme {
            case 13: // Front Page: the photo belongs to the first column.
                let gutter = short * 0.05
                if b != nil {
                    let h = box.height * 0.34 * plate
                    picture = CGRect(x: box.minX, y: box.minY, width: box.width, height: h)
                    a.box = box.divided(atDistance: h + gutter, from: .minYEdge).remainder
                } else if wide {
                    let w = box.width * 0.25 * plate
                    picture = CGRect(x: box.minX, y: box.minY + gutter * 0.7, width: w, height: box.height - gutter * 0.7)
                    a.box = box.divided(atDistance: w + gutter, from: .minXEdge).remainder
                        .divided(atDistance: short * 0.025, from: .minYEdge).remainder
                } else {
                    let h = box.height * 0.24 * plate
                    picture = CGRect(x: box.minX, y: box.minY + gutter * 0.7, width: box.width, height: h)
                    a.box = box.divided(atDistance: h + gutter * 1.6, from: .minYEdge).remainder
                }
            case 19: // Sleeve: one whole leaf for the record when folded.
                let gutter = short * 0.07
                if let right = b {
                    // Do not borrow space across a physical seam.
                    picture = a.zone.divided(atDistance: a.zone.height * plate, from: .minYEdge).slice
                    a = right
                    b = nil
                } else if wide {
                    let w = max(0, box.width * 0.33 * plate - bleed * (1 - plate))
                    picture = zone.divided(atDistance: w + bleed, from: .minXEdge).slice
                    a.box = box.divided(atDistance: w + gutter, from: .minXEdge).remainder
                } else {
                    let h = box.height * 0.30 * plate
                    picture = zone.divided(atDistance: h, from: .minYEdge).slice
                    a.box = box.divided(atDistance: h + gutter * 0.7, from: .minYEdge).remainder
                }
            default: picture = nil
            }
            main = a
            other = b
        }
    }
}
