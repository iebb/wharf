import UIKit

extension PosterSceneArt {
    /// A fixed waterfront. The lit windows belong to the buildings, even
    /// when the lyric is a single word with no timing information.
    func skyline() {
        let floors = [2, 4, 3, 6, 3, 2, 5, 3, 4]
        let bay = bounds.width / CGFloat(floors.count)
        let story = short * 0.052
        let pane = min(bay * 0.14, story * 0.32)
        for (i, levels) in floors.enumerated() {
            let x = bounds.minX + CGFloat(i) * bay
            let top = bounds.maxY - CGFloat(levels) * story
            cg.setFillColor(wash)
            cg.fill(CGRect(x: x, y: top, width: bay, height: bounds.maxY - top))
            if levels >= 5 {
                cg.fill(CGRect(x: x + bay * 0.2, y: top - story * 0.4, width: bay * 0.5, height: story * 0.4))
                cg.fill(CGRect(x: x + bay * 0.4, y: top - story, width: pane * 0.4, height: story))
            }
            cg.setFillColor(detail)
            for j in 0..<levels {
                let y = top + (CGFloat(j) + 0.5) * story - pane / 2
                for k in 1...3 where (i + j * 2 + k * 3) % 5 < 2 {
                    let left = x + CGFloat(k) * bay / 4 - pane / 2
                    cg.fill(CGRect(x: left, y: y, width: pane, height: pane))
                }
            }
        }
    }
}
