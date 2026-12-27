import ImageIO
import SwiftUI
import UIKit

struct ImageViewerScreen: View {
    @EnvironmentObject private var viewer: ViewerCenter
    var inColumn = false

    var body: some View {
        let gallery = viewer.gallery.flatMap { $0.files.indices.contains($0.index) ? $0 : nil }
        ViewerChrome(title: gallery.map { $0.files[$0.index].name } ?? "", inColumn: inColumn) {
            viewer.closeSurface()
        } actions: {
            if let gallery { FileActionsMenu(file: gallery.files[gallery.index]) }
        } content: {
            if let gallery {
                let pages = TabView(selection: Binding(get: { gallery.index }, set: { viewer.gallery?.index = $0 })) {
                    ForEach(Array(gallery.files.enumerated()), id: \.element.id) { offset, file in
                        ImagePage(file: file).tag(offset)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .background(Color(.systemBackground))
                if inColumn {
                    VStack(spacing: 0) {
                        pages
                        Divider()
                        HStack { pager(gallery) }.padding(.horizontal, 16).padding(.vertical, 4)
                    }
                } else {
                    pages.toolbar { ToolbarItemGroup(placement: .bottomBar) { pager(gallery) } }
                }
            }
        }
        .viewerActions(.images)
    }

    @ViewBuilder private func pager(_ gallery: ImageGallery) -> some View {
        // Accent while usable; disabled keeps the system's dimmed look.
        Button { viewer.gallery?.index -= 1 } label: { Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44) }
            .tint(WharfColor.accent)
            .disabled(gallery.index == 0)
            .accessibilityLabel("Previous Image")
        Spacer()
        Text("\(gallery.index + 1) of \(gallery.files.count)").font(.footnote).monospacedDigit()
        Spacer()
        Button { viewer.gallery?.index += 1 } label: { Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44) }
            .tint(WharfColor.accent)
            .disabled(gallery.index + 1 >= gallery.files.count)
            .accessibilityLabel("Next Image")
    }
}

private struct ImagePage: View {
    @EnvironmentObject private var model: AppModel
    let file: FileRef
    @State private var image: UIImage?
    @State private var failed: String?

    var body: some View {
        Group {
            if let image {
                ZoomableImageView(image: image, name: file.name)
            } else if let failed {
                WharfEmptyState(Text("Couldn't Read Image"), systemImage: "exclamationmark.triangle",
                                description: Text(failed)) {
                    Button("Try Again") { self.failed = nil; Task { await load() } }
                        .buttonStyle(.wharfPrimaryInline)
                }
            } else {
                ProgressView("Loading…")
            }
        }
        .task(id: file.id) { await load() }
    }

    private func load() async {
        do {
            #if DEBUG
            let sample = model.telegramSampleData(file)
            #else
            let sample: Data? = nil
            #endif
            let data: Data
            let response: URLResponse?
            if let sample {
                data = sample
                response = nil
            } else {
                let spec = try model.spec(for: file.location, directory: file.directory)
                if spec.kind == "local" {
                    let url = URL(fileURLWithPath: spec.root, isDirectory: true).appendingPathComponent(file.name)
                    data = try await Task.detached { try Data(contentsOf: url, options: .mappedIfSafe) }.value
                    response = nil
                } else {
                    let stream = try await StreamSession.open(spec: spec, path: file.openPath)
                    defer { Task { await stream.close() } }
                    let (bytes, streamResponse) = try await URLSession.shared.data(from: stream.url)
                    data = bytes
                    response = streamResponse
                }
            }
            image = try await Task.detached { try ImageDecoding.page(data, response: response) }.value
            failed = nil
        } catch let error as ImagePageFailure {
            failed = error.message
        } catch {
            failed = PlaybackText.readMessage(code: (error as? EngineFailure)?.code ?? "other")
        }
    }
}

enum ImagePageFailure: Error, Equatable {
    case read, decode

    var message: String {
        switch self {
        case .read: PlaybackText.readMessage(code: "other")
        case .decode: String(localized: "This image couldn't be decoded.")
        }
    }
}

enum ImageDecoding {
    /// Only the local and in-memory branches have no response. A loopback
    /// stream error can have a body, but it's never a photo or a user message.
    static func page(_ data: Data, response: URLResponse?) throws(ImagePageFailure) -> UIImage {
        if let response {
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw .read }
        }
        guard let image = downsample(data, maxPixel: 4096) else { throw .decode }
        return image
    }

    /// Decodes at most `maxPixel` on the long edge, so a huge photo can't exhaust memory.
    static func downsample(_ data: Data, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// The zoomable image as VoiceOver sees it: one image element named after
/// the file.
struct ZoomableImageView: View {
    let image: UIImage
    let name: String

    var body: some View {
        ZoomableImage(image: image)
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityAddTraits(.isImage)
    }
}

/// Aspect-fit image with native pinch and double-tap zoom.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomingScrollView {
        let view = ZoomingScrollView()
        view.setImage(image)
        return view
    }

    func updateUIView(_ view: ZoomingScrollView, context: Context) {
        view.setImage(image)
    }
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    private var fittedViewport = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        bounces = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = false
        addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setImage(_ image: UIImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        fittedViewport = .zero
        setZoomScale(1, animated: false)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let viewport = bounds.size
        guard let size = imageView.image?.size, size.width > 0, size.height > 0,
              viewport.width > 0, viewport.height > 0 else { return }
        if fittedViewport != viewport {
            // Fit the zoom target itself, not a viewport full of letterboxing.
            // Keep the same fractional center on rotation, clamped to the new edges.
            func center(_ offset: CGFloat, _ length: CGFloat, _ extent: CGFloat) -> CGFloat {
                length > 0 && extent > length ? (offset + length / 2) / extent : 0.5
            }
            let x = center(contentOffset.x, fittedViewport.width, contentSize.width)
            let y = center(contentOffset.y, fittedViewport.height, contentSize.height)
            fittedViewport = viewport
            let scale = min(viewport.width / size.width, viewport.height / size.height)
            let fit = CGSize(width: size.width * scale, height: size.height * scale)
            imageView.bounds = CGRect(origin: .zero, size: fit)
            contentSize = CGSize(width: fit.width * zoomScale, height: fit.height * zoomScale)
            contentOffset = CGPoint(x: Self.origin(x * contentSize.width, viewport.width, contentSize.width),
                                    y: Self.origin(y * contentSize.height, viewport.height, contentSize.height))
        }
        centerImage()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    // UIScrollView scales the target on pinch. Only center an axis that
    // still fits; its empty space never becomes scrollable content.
    private func centerImage() {
        imageView.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                   y: max(bounds.height, contentSize.height) / 2)
    }

    private static func origin(_ center: CGFloat, _ length: CGFloat, _ extent: CGFloat) -> CGFloat {
        max(0, min(center - length / 2, extent - length))
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    /// Double-tap zoom animates unless Reduce Motion is on; then it jumps.
    nonisolated static func animatesZoom(reduceMotion: Bool) -> Bool { !reduceMotion }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        toggleZoom(at: gesture.location(in: imageView), reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }

    func toggleZoom(at point: CGPoint, reduceMotion: Bool) {
        let animated = Self.animatesZoom(reduceMotion: reduceMotion)
        if zoomScale > 1 {
            setZoomScale(1, animated: animated)
        } else {
            let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
            let origin = CGPoint(x: Self.origin(point.x, size.width, imageView.bounds.width),
                                 y: Self.origin(point.y, size.height, imageView.bounds.height))
            zoom(to: CGRect(origin: origin, size: size), animated: animated)
        }
    }
}
