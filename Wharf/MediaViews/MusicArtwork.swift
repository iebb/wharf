import AVFoundation
import ImageIO
import UIKit

/// Decode embedded bytes or an existing on-device thumbnail. Playback can
/// also read a bounded prefix of the current WebDAV FLAC while online.
/// Input and encoded dimensions are capped before ImageIO downsamples.
enum MusicArtwork {
    static let inputLimit = MediaLimits.perFileBudget
    static let playerPixels = 768
    // An engine call already in flight can't be cancelled. Keep rapid track
    // changes from starting overlapping artwork reads.
    private static let webDAVSlot = AsyncLimiter(1)

    struct WebDAVFLAC: Sendable {
        let source: any ByteRangeSource
        let size: Int64

        static func forPlayback(spec: EngineSpec, file: FileRef, size: Int64?) -> Self? {
            guard spec.kind == "webdav", (file.name as NSString).pathExtension.lowercased() == "flac",
                  let size, size > 1 else { return nil }
            return Self(source: EngineRangeSource(spec: spec, name: file.openPath, expectedSize: size), size: size)
        }
    }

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

    /// Prefer usable art from the open asset, then the matching Music thumbnail.
    /// A missing/bad cache image isn't a reliable negative; don't write a
    /// Music record from this artwork-only lookup.
    @concurrent
    static func forPlayback(embedded: Data?, from url: URL, cacheKey: String?, allowHeaderFallback: Bool = true,
                            webDAVFLAC: WebDAVFLAC? = nil, remoteOnline: @MainActor @Sendable () -> Bool = { true },
                            cache: MediaDetailsCache = .shared) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if let cover = image(embedded) { return cover }
        guard !Task.isCancelled else { return nil }
        if let cacheKey, let cover = image(cache.record(for: cacheKey)?.thumbnail) { return cover }
        guard allowHeaderFallback, !Task.isCancelled else { return nil }
        let art: Data?
        if url.isFileURL {
            let source = BoundedSource(LocalFileSource(url: url))
            art = (try? await MediaHeaderReader.audio(source, fileExtension: url.pathExtension))?.artwork
        } else if let webDAVFLAC {
            art = await flacPrefixArt(webDAVFLAC, remoteOnline: remoteOnline)
        } else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        return image(art)
    }

    private static func flacPrefixArt(_ file: WebDAVFLAC, remoteOnline: @MainActor @Sendable () -> Bool) async -> Data? {
        // Only the existing Music header window, from byte zero. If the
        // server ignores Range, the engine still caps the body we consume and
        // a prefix is still correctly positioned. Never chase a larger block.
        guard file.size > 1, await webDAVSlot.acquire() else { return nil }
        let length = Int(min(Int64(MediaLimits.audioWindow), file.size - 1))
        let source = BoundedSource(file.source, budget: length)
        let bytes: [UInt8]?
        if !Task.isCancelled, await remoteOnline() {
            bytes = try? await source.read(offset: 0, length: length)
        } else {
            bytes = nil
        }
        await webDAVSlot.release()
        guard !Task.isCancelled, let bytes, await source.fileSize == file.size else { return nil }
        return FLACReader.parse(bytes).tags.artwork
    }

    private static func image(_ data: Data?) -> UIImage? {
        thumbnail(data, pixels: playerPixels).flatMap { UIImage(data: $0)?.preparingForDisplay() }
    }
}
