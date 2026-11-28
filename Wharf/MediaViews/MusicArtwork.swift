import AVFoundation
import ImageIO
import UIKit

/// Only decode embedded bytes or an existing on-device thumbnail. The input
/// and encoded dimensions are capped before asking ImageIO to downsample.
enum MusicArtwork {
    static let inputLimit = MediaLimits.perFileBudget
    static let playerPixels = 768

    static func thumbnail(_ data: Data?, pixels: Int) -> Data? {
        guard let data, !data.isEmpty, data.count <= inputLimit,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 32_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: pixels,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return ThumbnailRendering.jpeg(image, orientation: nil)
    }

    /// Playback already obtained the common metadata from its open asset. If
    /// it has no usable picture, try the existing Music cache, then the same
    /// bounded header parser as Music *only* on the resolved local file.
    @concurrent
    static func forPlayback(embedded: Data?, from url: URL, cacheKey: String?, allowLocalFallback: Bool = true, cache: MediaDetailsCache = .shared) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if let cover = image(embedded) { return cover }
        guard !Task.isCancelled else { return nil }
        if let cacheKey, let cover = image(cache.record(for: cacheKey)?.thumbnail) { return cover }
        guard allowLocalFallback, url.isFileURL, !Task.isCancelled else { return nil }
        let source = BoundedSource(LocalFileSource(url: url))
        let tags = try? await MediaHeaderReader.audio(source, fileExtension: url.pathExtension)
        guard !Task.isCancelled else { return nil }
        return image(tags?.artwork)
    }

    private static func image(_ data: Data?) -> UIImage? {
        thumbnail(data, pixels: playerPixels).flatMap { UIImage(data: $0)?.preparingForDisplay() }
    }
}
