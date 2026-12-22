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

    static func withinDimensionLimits(width: Int, height: Int) -> Bool {
        (0...8192).contains(width) && (0...8192).contains(height) && width * height <= 32_000_000
    }

    static func hasUsableDimensions(_ data: Data) -> Bool { imageSource(data) != nil }

    private static func imageSource(_ data: Data?) -> CGImageSource? {
        guard !Task.isCancelled, let data, !data.isEmpty, data.count <= inputLimit,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, withinDimensionLimits(width: width, height: height) else { return nil }
        return source
    }

    private static func downsample(_ data: Data?, pixels: Int) -> CGImage? {
        guard let source = imageSource(data), pixels > 0, !Task.isCancelled else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    static func thumbnail(_ data: Data?, pixels: Int) -> Data? {
        guard let image = downsample(data, pixels: pixels), !Task.isCancelled else { return nil }
        return ThumbnailRendering.jpeg(image, orientation: nil)
    }

    /// The open asset is authoritative. For app-owned files we can also
    /// resolve picture roles or replace a tiny preview from this very file.
    /// The opaque listing key cannot establish the local revision at play
    /// time, even on a cache hit. Never publish or write a stale cell image.
    @concurrent
    static func forPlayback(embedded: Data?, from url: URL, cacheKey: String?, allowHeaderFallback: Bool = true,
                            webDAVFLAC: WebDAVFLAC? = nil, remoteOnline: @MainActor @Sendable () -> Bool = { true },
                            cache: MediaDetailsCache = .shared) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let native = image(embedded)
        guard !Task.isCancelled else { return nil }
        if allowHeaderFallback, let local = PlaybackFileSource.ownedURL(url) {
            let ext = local.pathExtension.lowercased()
            // Unlike MP4 covr, ID3 and FLAC can label the first image as a
            // back or icon and put the front later in the same header.
            guard !Task.isCancelled else { return nil }
            if let native, edge(native) > MediaLoader.artworkPixels, ext != "flac", ext != "mp3" { return native }
            guard let file = PlaybackFileSource(ownedURL: local) else { return native }
            let tags = try? await MediaHeaderReader.audio(BoundedSource(file), fileExtension: ext)
            let cover = bestCover(native: native, bytes: embedded, pictures: tags?.pictures ?? [])
            guard await file.finish(), !Task.isCancelled else { return nil }
            return cover.image
        }
        // Never reopen a provider URL or an offline/attachment lease. Non-file
        // playback keeps the existing native → exact cache → prefix gates.
        guard !Task.isCancelled else { return nil }
        if let native { return native }
        if let cacheKey, let cover = image(cache.record(for: cacheKey)?.thumbnail) { return cover }
        guard allowHeaderFallback, !url.isFileURL, !Task.isCancelled, let webDAVFLAC else { return nil }
        let art = await flacPrefixArt(webDAVFLAC, remoteOnline: remoteOnline)
        guard !Task.isCancelled else { return nil }
        return image(art)
    }

    /// AVFoundation may expose a blank first value or omit a picture from
    /// common metadata. Inspect only values already in memory and the bytes
    /// supplied for this playback, never reload a metadata item or open a URL.
    @concurrent static func telegramDetails(asset: AVURLAsset, filename: String, embedded: Data?, header: TelegramMusicHeader?) async
        -> (tags: AudioTags, image: UIImage?) {
        var tags = await header?.tags() ?? AudioTags()
        let stem = MusicTitle.display(metadata: nil, filename: filename)
        tags.title = TelegramTrackPresentation.songTitle(tags.title, filename: filename, stem: stem)
        tags.artist = TelegramTrackPresentation.performer(tags.artist)
        var items: [AVMetadataItem] = []
        if case let .loaded(common) = asset.status(of: .commonMetadata) { items.append(contentsOf: common.prefix(64)) }
        if case let .loaded(all) = asset.status(of: .metadata) { items.append(contentsOf: all.prefix(64)) }
        for item in items {
            guard !Task.isCancelled else { return (AudioTags(), nil) }
            // The raw value can already be present before AVFoundation has
            // materialized the corresponding stringValue or dataValue.
            func loadedText() -> String? {
                if case let .loaded(text?) = item.status(of: .stringValue) { return text }
                if case let .loaded(value) = item.status(of: .value) { return value as? String }
                return nil
            }
            switch item.commonKey {
            case .commonKeyTitle where tags.title == nil:
                tags.title = TelegramTrackPresentation.songTitle(loadedText(), filename: filename, stem: stem)
            case .commonKeyArtist where tags.artist == nil:
                tags.artist = TelegramTrackPresentation.performer(loadedText())
            case .commonKeyArtwork where tags.pictures.count < AudioTags.pictureLimit:
                let data: Data?
                if case let .loaded(bytes?) = item.status(of: .dataValue) { data = bytes }
                else if case let .loaded(value) = item.status(of: .value) { data = value as? Data }
                else { continue }
                if let data, data != embedded { tags.addPicture(.init(type: 0, data: data)) }
            default: break
            }
        }
        return (tags, bestCover(native: image(embedded), bytes: embedded, pictures: tags.pictures).image)
    }

    private static func edge(_ image: UIImage) -> Int {
        max(image.cgImage?.width ?? 0, image.cgImage?.height ?? 0)
    }

    /// Same selection as Now Playing, but downsample only the selected
    /// picture to the catalog size. Never give an embedded back or file icon
    /// precedence over a valid tagged front just because it was listed first.
    static func catalogThumbnail(embedded: Data?, tags: AudioTags, pixels: Int) -> Data? {
        let choice = bestCover(native: image(embedded), bytes: embedded, pictures: tags.pictures)
        return thumbnail(choice.bytes ?? tags.artwork, pixels: pixels)
    }

    private static func bestCover(native: UIImage?, bytes: Data?, pictures: [AudioTags.Picture]) -> (image: UIImage?, bytes: Data?) {
        var best = native
        var chosen = native == nil ? nil : bytes
        // AV common metadata doesn't report a role. If it matches a parsed
        // picture, use that role; otherwise treat it as unspecified art.
        var priority = pictures.first { $0.data == bytes }?.priority ?? 1
        for picture in pictures {
            guard !Task.isCancelled else { return (nil, nil) }
            if let best, picture.priority > priority || (picture.priority == priority && edge(best) > MediaLoader.artworkPixels) { break }
            guard picture.data != bytes, let candidate = image(picture.data) else { continue }
            if let best, picture.priority == priority, edge(candidate) <= edge(best) { continue }
            best = candidate
            chosen = picture.data
            priority = picture.priority
        }
        return (best, chosen)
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
        // ImageIO decoded and oriented the thumbnail immediately; don't
        // re-encode a player's full-size cover through the catalog's JPEG.
        guard let image = downsample(data, pixels: playerPixels), !Task.isCancelled else { return nil }
        return UIImage(cgImage: image)
    }
}
