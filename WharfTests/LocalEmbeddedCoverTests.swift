import Foundation
import Testing
import UIKit
@testable import Wharf

/// Synthetic tag windows, not playable recordings. No AV asset, engine,
/// account, sibling artwork or provider is needed to recover these covers.
@Suite(.timeLimit(.minutes(1)))
struct LocalEmbeddedCoverTests {
    @Test(arguments: ["mp3", "m4a", "flac"])
    @MainActor func currentFullCoverBeatsCellAndTinyNative(ext: String) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaDetailsCache(directory: root.appending(path: "Cache"), capacity: 2 << 20)
        let url = root.appending(path: "Synthetic.\(ext)")
        let full = cover(1024)
        let bad = Data([0xff, 0xd8])
        let bytes: [UInt8]
        switch ext {
        case "mp3": bytes = id3([apic(bad), apic(full)])
        case "m4a": bytes = m4a([bad, full]) // moov beyond the first window
        default: bytes = flac([picture(bad), picture(full)], padding: MediaLimits.audioWindow)
        }
        try Data(bytes).write(to: url)
        let file = FileRef(location: .local, directory: root.lastPathComponent, name: url.lastPathComponent,
                           size: Int64(bytes.count), modTime: "2026-01-01T00:00:00Z")
        let key = file.musicCacheKey
        let cell = try #require(MusicArtwork.thumbnail(cover(300), pixels: MediaLoader.artworkPixels))
        cache.store(MediaRecord(details: MediaDetails(title: "Previous revision"), thumbnail: cell), for: key)
        let embedded: [Data?] = [nil, bad, cover(24)]
        for native in embedded {
            let result = await MusicArtwork.forPlayback(embedded: native, from: url, cacheKey: key, cache: cache)
            #expect(result?.cgImage?.width == MusicArtwork.playerPixels)
        }
        // Reusing the same listing key must not resurrect a removed cover.
        try Data(count: bytes.count).write(to: url, options: .atomic)
        #expect(await MusicArtwork.forPlayback(embedded: nil, from: url, cacheKey: key, cache: cache) == nil)
        #expect(cache.record(for: key)?.thumbnail == cell)
        #expect(cache.record(for: key)?.details.title == "Previous revision")
    }

    @Test @MainActor func telegramPlaybackRecoversOnlyCompleteAlreadyReadPictures() async {
        let front = cover(48)
        for bytes in [flac([picture(front)]), id3([apic(front)]), m4a([front], padding: 0)] {
            var header = TelegramMusicHeader(size: Int64(bytes.count + 8_192))
            header.observe(Data(bytes.dropFirst(8)), offset: 8) // no guessing across a gap
            #expect(await header.tags().artwork == nil)
            header.observe(Data(bytes.prefix(16)), offset: 0)
            header.observe(Data(bytes.dropFirst(8)), offset: 8) // overlapping ranges
            #expect(await header.tags().artwork == front)
        }
        let large = flac([picture(front)], padding: MediaLimits.audioWindow)
        var capped = TelegramMusicHeader(size: Int64(large.count + 1))
        capped.observe(Data(large), offset: 0)
        #expect(await capped.tags().artwork == nil)
        let truncated = flac([picture(front)])
        var partial = TelegramMusicHeader(size: Int64(truncated.count))
        partial.observe(Data(truncated), offset: 0)
        #expect(await partial.tags().artwork == nil)
    }

    @Test @MainActor func labeledFrontBeatsNativeBackOrIcon() async throws {
        let back = cover(640), icon = cover(32), front = cover(512)
        let bad = Data([0xff, 0xd8])
        let blocks = [picture(icon, type: 1), picture(back, type: 4), picture(bad), picture(front)]
        let frames = [apic(icon, type: 1), apic(back, type: 4), apic(bad), apic(front)]
        #expect(FLACReader.parse(flac(blocks)).tags.artwork == front)
        #expect(ID3Reader.parse(id3(frames)).artwork == front)
        let selected = MusicArtwork.catalogThumbnail(embedded: back, tags: FLACReader.parse(flac(blocks)).tags, pixels: 640)
        #expect(selected == MusicArtwork.thumbnail(front, pixels: 640))
        for (ext, bytes) in [("flac", flac(blocks)), ("mp3", id3(frames))] {
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString + "." + ext)
            defer { try? FileManager.default.removeItem(at: url) }
            try Data(bytes).write(to: url)
            for native in [back, icon] {
                let result = await MusicArtwork.forPlayback(embedded: native, from: url, cacheKey: nil)
                #expect(result?.cgImage?.width == 512)
            }
        }
    }

    @Test @MainActor func rejectsLinksBadLengthsUnsafeDimensionsAndTruncation() {
        let png = cover(40)
        // Use valid image bytes even in the linked cases: a decoder succeeding
        // would not establish that the field contains an embedded picture.
        let invalid: [[UInt8]] = [
            picture(png, mime: "-->"), picture(png, type: 21), picture(png, width: 8193),
            picture(png, width: 6000, height: 6000), picture(png, length: png.count - 1),
            picture(png, length: Int(UInt32.max)), picture(cover(8193, height: 1)),
            picture(Data([0xff, 0xd8])), [0, 0, 0, 3]
        ]
        for block in invalid {
            #expect(FLACReader.parse(flac([block])).tags.artwork == nil)
            #expect(FLACReader.parse(flac([block, picture(png)])).tags.artwork == png)
        }
        #expect(FLACReader.parse(Array(flac([picture(png)]).dropLast())).tags.artwork == nil)
        #expect(ID3Reader.parse(id3([apic(png, mime: "-->")])).artwork == nil)
        #expect(ID3Reader.parse(Array(id3([apic(png)]).dropLast())).artwork == nil)
        let oversized = [UInt8](repeating: 0xff, count: 7)
        let hugeChild = be32(1) + Array("meta".utf8) + [0x7f] + oversized
        #expect(MP4TagReader.parseMoov(box("moov", hugeChild)).artwork == nil)
    }

    @Test @MainActor func nativeAndLeaseBoundaries() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(m4a([cover(600)])).write(to: url)
        let native = await MusicArtwork.forPlayback(embedded: cover(420), from: url, cacheKey: nil)
        #expect(native?.cgImage?.width == 420)
        #expect(await MusicArtwork.forPlayback(embedded: nil, from: url, cacheKey: nil, allowHeaderFallback: false) == nil)
        let tiny = cover(16)
        let lease = await MusicArtwork.forPlayback(embedded: tiny, from: url, cacheKey: nil, allowHeaderFallback: false)
        #expect(lease?.cgImage?.width == 16)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await MusicArtwork.forPlayback(embedded: tiny, from: url, cacheKey: nil)
        }
        #expect(await cancelled.value == nil)
        #expect(PlaybackFileSource.ownedURL(URL(fileURLWithPath: "/FileProvider/External/Synthetic.m4a")) == nil)
        let link = URL.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: link) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(await MusicArtwork.forPlayback(embedded: nil, from: link, cacheKey: nil) == nil)
    }

    @Test func replacementCannotMixSpansOrPublishTheOldRevision() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mp3")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([1, 2]).write(to: url)
        let owned = try #require(PlaybackFileSource.ownedURL(url))
        let file = try #require(PlaybackFileSource(ownedURL: owned))
        let source = BoundedSource(file)
        #expect(try await source.read(offset: 0, length: 1) == [1])
        try Data([3, 4]).write(to: url, options: .atomic)
        #expect(try await source.read(offset: 1, length: 1) == [2])
        #expect(await file.finish() == false)
    }

    @Test func oversizedFLACStopsAtExistingReadAndCandidateLimits() async throws {
        let source = BoundedSource(HugePicture())
        let tags = try await MediaHeaderReader.audio(source, fileExtension: "flac")
        #expect(tags.artwork == nil)
        #expect(await source.bytesRead == MediaLimits.perFileBudget)
        #expect(await source.requests == 3) // 256 KiB + 4 MiB + remaining budget
        let many = Array(repeating: picture(Data([0xff, 0xd8])), count: 20)
        #expect(FLACReader.parse(flac(many)).tags.pictures.count == AudioTags.pictureLimit)
    }

    private struct HugePicture: ByteRangeSource {
        func read(offset: Int64, length: Int) async throws -> RangeChunk {
            #expect(length <= MediaLimits.maxRangeBytes)
            var bytes = [UInt8](repeating: 0, count: length)
            if offset == 0 { bytes.replaceSubrange(0..<8, with: Array("fLaC".utf8) + [0x86, 0xff, 0xff, 0xff]) }
            return RangeChunk(bytes: bytes, fileSize: 20 << 20)
        }
    }

    @MainActor private func cover(_ side: CGFloat, height: CGFloat? = nil) -> Data {
        let size = CGSize(width: side, height: height ?? side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.purple.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func be32(_ value: Int) -> [UInt8] {
        [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
    }

    private func picture(_ data: Data, type: Int = 3, mime: String = "image/png", width: Int = 0,
                         height: Int = 0, length: Int? = nil) -> [UInt8] {
        var body = be32(type) + be32(mime.utf8.count) + Array(mime.utf8) + be32(0)
        body += be32(width) + be32(height) + be32(24) + be32(0)
        body += be32(length ?? data.count) + Array(data)
        return body
    }

    private func flac(_ pictures: [[UInt8]], padding: Int = 0) -> [UInt8] {
        var bytes = Array("fLaC".utf8)
        func block(_ type: UInt8, _ data: [UInt8]) {
            bytes.append(type)
            bytes.append(contentsOf: be32(data.count).suffix(3))
            bytes += data
        }
        block(0, Array(repeating: 0, count: 34))
        if padding > 0 { block(1, Array(repeating: 0, count: padding)) }
        for (index, data) in pictures.enumerated() { block(index == pictures.count - 1 ? 0x86 : 6, data) }
        return bytes
    }

    private func apic(_ data: Data, type: UInt8 = 3, mime: String = "image/png") -> [UInt8] {
        let body: [UInt8] = [0] + Array(mime.utf8) + [0, type, 0] + Array(data)
        return Array("APIC".utf8) + be32(body.count) + [0, 0] + body
    }

    private func id3(_ pictures: [[UInt8]]) -> [UInt8] {
        let frames = pictures.flatMap { $0 }
        let size = [21, 14, 7, 0].map { UInt8((frames.count >> $0) & 0x7f) }
        return Array("ID3".utf8) + [3, 0, 0] + size + frames
    }

    private func box(_ kind: String, _ bytes: [UInt8]) -> [UInt8] {
        be32(bytes.count + 8) + Array(kind.utf8) + bytes
    }

    private func m4a(_ pictures: [Data], padding: Int = MediaLimits.audioWindow) -> [UInt8] {
        var bytes = box("ftyp", Array("M4A ".utf8) + be32(0))
        bytes += box("mdat", Array(repeating: 0, count: padding))
        let fields = pictures.flatMap { box("data", be32(14) + be32(0) + Array($0)) }
        let list = box("ilst", box("covr", fields))
        bytes += box("moov", box("udta", box("meta", be32(0) + list)))
        return bytes
    }
}
