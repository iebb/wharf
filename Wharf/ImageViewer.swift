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
                WharfEmptyState(Text("Couldn't Read “\(file.name)”"), systemImage: "exclamationmark.triangle",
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
            if let sample {
                data = sample
            } else {
                let spec = try model.spec(for: file.location, directory: file.directory)
                if spec.kind == "local" {
                    let url = URL(fileURLWithPath: spec.root, isDirectory: true).appendingPathComponent(file.name)
                    data = try await Task.detached { try Data(contentsOf: url, options: .mappedIfSafe) }.value
                } else {
                    let stream = try await StreamSession.open(spec: spec, path: file.openPath)
                    defer { Task { await stream.close() } }
                    data = try await URLSession.shared.data(from: stream.url).0
                }
            }
            guard let decoded = await Task.detached(operation: { ImageDecoding.downsample(data, maxPixel: 4096) }).value else {
                failed = String(localized: "This image couldn't be decoded.")
                return
            }
            image = decoded
        } catch {
            failed = PlaybackText.readMessage(code: (error as? EngineFailure)?.code ?? "other")
        }
    }
}

enum ImageDecoding {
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
        view.imageView.image = image
        return view
    }

    func updateUIView(_ view: ZoomingScrollView, context: Context) {
        if view.imageView.image !== image {
            view.imageView.image = image
            view.setZoomScale(1, animated: false)
        }
    }
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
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

    override func layoutSubviews() {
        super.layoutSubviews()
        if zoomScale == 1 {
            imageView.frame = bounds
            contentSize = bounds.size
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    /// Double-tap zoom animates unless Reduce Motion is on; then it jumps.
    nonisolated static func animatesZoom(reduceMotion: Bool) -> Bool { !reduceMotion }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        let animated = Self.animatesZoom(reduceMotion: UIAccessibility.isReduceMotionEnabled)
        if zoomScale > 1 {
            setZoomScale(1, animated: animated)
        } else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: animated)
        }
    }
}
