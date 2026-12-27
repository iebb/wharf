import Testing
import UIKit
@testable import Wharf

@MainActor
struct PhotoViewerZoomTests {
    private func image(_ size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    @Test(arguments: [true, false])
    func panoramaKeepsPixelsInViewAtBothPanLimitsAndAfterRotation(horizontal: Bool) {
        let portrait = CGSize(width: 300, height: 600)
        let landscape = CGSize(width: 600, height: 300)
        let viewport = horizontal ? portrait : landscape
        let panorama = horizontal ? CGSize(width: 300, height: 3) : CGSize(width: 3, height: 300)
        let view = ZoomingScrollView(frame: CGRect(origin: .zero, size: viewport))
        view.setImage(image(panorama))
        view.layoutIfNeeded()
        #expect(view.viewForZooming(in: view) === view.imageView)
        #expect(view.imageView.bounds.size == panorama)

        // This point is in the letterbox, outside the fitted image.
        let tap = view.imageView.convert(CGPoint(x: 5, y: 5), from: view)
        #expect(!view.imageView.bounds.contains(tap))
        view.toggleZoom(at: tap, reduceMotion: true)
        view.layoutIfNeeded()
        #expect(abs(view.zoomScale - 2.5) < 0.01)
        #expect(view.imageView.frame.intersects(view.bounds))
        view.setZoomScale(view.maximumZoomScale, animated: false)
        for size in [viewport, horizontal ? landscape : portrait] {
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutIfNeeded()
            #expect(view.zoomScale == 5)
            let end = CGPoint(x: max(view.contentSize.width - size.width, 0),
                              y: max(view.contentSize.height - size.height, 0))
            #expect(horizontal ? end.x > 0 && end.y == 0 : end.x == 0 && end.y > 0)
            for offset in [CGPoint.zero, end] {
                view.setContentOffset(offset, animated: false)
                view.layoutIfNeeded()
                let frame = view.imageView.frame
                #expect(frame.intersects(view.bounds))
                let span = horizontal ? frame.width : frame.height
                #expect(abs(span - 5 * (horizontal ? size.width : size.height)) < 0.5)
                let gap = horizontal ? frame.midY - view.bounds.midY : frame.midX - view.bounds.midX
                #expect(abs(gap) < 0.5)
            }
        }
        view.toggleZoom(at: .zero, reduceMotion: true)
        view.layoutIfNeeded()
        #expect(view.zoomScale == 1)
        #expect(view.imageView.frame.intersects(view.bounds))
        #expect(ZoomingScrollView.animatesZoom(reduceMotion: false))
        #expect(!ZoomingScrollView.animatesZoom(reduceMotion: true))
    }
}
