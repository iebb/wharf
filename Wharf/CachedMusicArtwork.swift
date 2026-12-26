import AVFoundation
import Darwin
import UIKit

/// The caller owns the verified stage and the rendition check for `fallback`.
/// Neither a listing key nor another audio transfer participates in this step.
enum CachedMusicArtwork {
    private static let pixels = 1024
    private static let byteLimit = 512 * 1024

    @concurrent static func prepare(file: URL, fallback: UIImage?, info: CachedMusicInfo) async
        -> (info: CachedMusicInfo, cover: Data?) {
        guard !Task.isCancelled, info.isValid, info.duration != nil, let local = stageURL(file),
              let source = PlaybackFileSource(ownedURL: local) else { return (info, nil) }

        // inspectAudio retains only the index thumbnail, not the full picture.
        // Revisit bounded header spans on one descriptor, not the audio stream.
        let tags = try? await MediaHeaderReader.audio(BoundedSource(source), fileExtension: local.pathExtension)
        var jpeg: Data?
        if let tags, tags.pictures.count > 1 {
            jpeg = MusicArtwork.catalogThumbnail(embedded: nil, tags: tags, pixels: pixels)
        } else {
            jpeg = MusicArtwork.thumbnail(tags?.artwork, pixels: pixels)
        }
        if jpeg == nil, !Task.isCancelled {
            jpeg = await nativeCover(at: local)
        }
        // The header and AV paths both redraw through MusicArtwork. Only a
        // particularly complex JPEG needs another pass to meet the byte cap.
        let cover: Data?
        if let jpeg, !jpeg.isEmpty, jpeg.count <= byteLimit {
            cover = jpeg
        } else if let image = jpeg.flatMap({ UIImage(data: $0) }) ?? fallback {
            cover = await encoded(image)
        } else {
            cover = nil
        }
        guard await source.finish(), !Task.isCancelled, let cover else { return (info, nil) }
        return (info.fillingThumbnail(from: cover), cover)
    }

    @concurrent static func encoded(_ image: UIImage) async -> Data? {
        guard !Task.isCancelled, let source = image.cgImage,
              MusicArtwork.withinDimensionLimits(width: source.width, height: source.height) else { return nil }
        let edge = CGFloat(max(source.width, source.height))
        let size = image.size // oriented points, including non-unit image scales
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let attempts: [(CGFloat, CGFloat)] = [(CGFloat(pixels), 0.82), (896, 0.7), (800, 0.55), (800, 0.4)]
        for (limit, quality) in attempts {
            guard !Task.isCancelled else { return nil }
            let scale = min(edge, limit) / max(size.width, size.height)
            let target = CGSize(width: max(1, (size.width * scale).rounded()),
                                height: max(1, (size.height * scale).rounded()))
            // A new raster normalizes orientation and carries no source metadata.
            let data = autoreleasepool {
                UIGraphicsImageRenderer(size: target, format: format).jpegData(withCompressionQuality: quality) { _ in
                    image.draw(in: CGRect(origin: .zero, size: target))
                }
            }
            if !data.isEmpty, data.count <= byteLimit, !Task.isCancelled { return data }
        }
        return nil
    }

    private static func nativeCover(at url: URL) async -> Data? {
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        guard let items = try? await asset.load(.commonMetadata), !Task.isCancelled,
              let item = items.prefix(64).first(where: { $0.commonKey == .commonKeyArtwork }),
              let bytes = try? await item.load(.dataValue) else { return nil }
        return MusicArtwork.thumbnail(bytes, pixels: pixels)
    }

    /// Stages live in the private cache or an isolated temporary store. Resolve
    /// only the container prefix; PlaybackFileSource rejects links below it.
    private static func stageURL(_ file: URL) -> URL? {
        guard file.isFileURL, file.host?.isEmpty != false,
              ["flac", "m4a", "mp3"].contains(file.pathExtension.lowercased()) else { return nil }
        let path = file.path(percentEncoded: false)
        guard !path.utf8.contains(0), !path.split(separator: "/").contains("..") else { return nil }
        for root in [URL.cachesDirectory, URL.temporaryDirectory] {
            guard let canonical = Darwin.realpath(root.path, nil) else { continue }
            defer { free(canonical) }
            let resolved = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            for directory in [root.path, resolved.path] {
                let prefix = directory.hasSuffix("/") ? directory : directory + "/"
                guard path.utf8.starts(with: prefix.utf8) else { continue }
                return resolved.appending(path: String(path.dropFirst(prefix.count)), directoryHint: .notDirectory)
            }
        }
        return nil
    }
}
