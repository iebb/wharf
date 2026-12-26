import AVFoundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Wharf

@MainActor
struct CachedMusicArtworkTests {
    @Test func embeddedFLACFrontBeatsFallbackAndKeepsInspectedFields() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".flac")
        defer { try? FileManager.default.removeItem(at: file) }
        let original = try jpegWithMetadata()
        try flacHeader(cover: original).write(to: file)
        let tags = AudioTags(title: "Harbor Light", artist: "North Pier", artwork: original)
        var info = CachedMusicInfo.make(tags: tags, observed: nil, duration: 62.5)
        info.sourceVersion = String(repeating: "a", count: 64)
        let fallback = image(width: 800, height: 1600)
        let result = await CachedMusicArtwork.prepare(file: file, fallback: fallback, info: info)
        let cover = try #require(result.cover)
        let thumbnail = try #require(result.info.thumbnail)
        #expect(result.info == info)
        #expect(cover.count <= 512 * 1024)
        #expect(thumbnail.count <= 8_000)
        let pixels = try #require(UIImage(data: cover)?.cgImage)
        #expect((800...1200).contains(pixels.width))
        #expect(pixels.height * 2 == pixels.width)
        let marker = Data("PrivateCameraModel".utf8)
        #expect(original.range(of: marker) != nil)
        #expect(cover.range(of: marker) == nil)
        #expect(thumbnail.range(of: marker) == nil)
    }

    #if DEBUG
    @Test func verifiedUntaggedStageUsesOnlyTheSuppliedFallback() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: file) }
        try await DebugMediaFixtures.writeAudio(to: file, seconds: 1, frequency: 440, tags: [])
        let observed = SongMetadata(title: "Bell Buoy", artist: "The Pilots")
        let inspection = await MusicPayload.inspectAudio(at: file, observed: observed)
        var info = try #require(inspection)
        info.sourceVersion = String(repeating: "b", count: 64)
        #expect(info.thumbnail == nil)
        let empty = await CachedMusicArtwork.prepare(file: file, fallback: nil, info: info)
        #expect(empty.cover == nil)
        #expect(empty.info == info)

        let raw = try #require(image(width: 1600, height: 800).cgImage)
        let portrait = UIImage(cgImage: raw, scale: 2, orientation: .right)
        let result = await CachedMusicArtwork.prepare(file: file, fallback: portrait, info: info)
        let cover = try #require(result.cover)
        let thumbnail = try #require(result.info.thumbnail)
        #expect(cover.count <= 512 * 1024)
        #expect(thumbnail.count <= 8_000)
        let large = try #require(UIImage(data: cover)?.cgImage)
        let small = try #require(UIImage(data: thumbnail)?.cgImage)
        #expect((800...1200).contains(large.height))
        #expect(large.width * 2 == large.height)
        #expect(small.width * 2 == small.height && small.height <= 160)
        #expect(result.info.title == "Bell Buoy")
        #expect(result.info.artist == "The Pilots")
        #expect(result.info.duration == info.duration)
        #expect(result.info.sourceVersion == info.sourceVersion)
        #expect(result.info.isValid)
    }
    #endif

    @Test func highDetailImageFitsBudgetAtPlayerResolution() async throws {
        // Unlike flat-color fixtures, this exercises the compression retries.
        let side = 1024
        var seed: UInt32 = 17
        let noise = Data((0..<(side * side)).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return UInt8(seed >> 24)
        })
        let provider = try #require(CGDataProvider(data: noise as CFData))
        let source = try #require(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8,
                                         bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                         provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        let bytes = try #require(await CachedMusicArtwork.encoded(UIImage(cgImage: source)))
        #expect(bytes.count <= 512 * 1024)
        let decoded = try #require(UIImage(data: bytes)?.cgImage)
        #expect((800...side).contains(decoded.width))
        #expect(decoded.width == decoded.height)
    }

    @Test func remoteAndLinkedAudioAreNotStages() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appending(path: "target.flac")
        let link = directory.appending(path: "link.flac")
        try flacHeader(cover: jpegWithMetadata()).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let remote = try #require(URL(string: "https://example.invalid/audio.flac"))
        let info = CachedMusicInfo(title: nil, artist: nil, duration: 10, thumbnail: nil)
        for file in [remote, link] {
            let result = await CachedMusicArtwork.prepare(file: file, fallback: image(width: 80, height: 80), info: info)
            #expect(result.cover == nil)
            #expect(result.info == info)
        }
    }

    private func image(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func jpegWithMetadata() throws -> Data {
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil))
        let source = try #require(image(width: 1600, height: 800).cgImage)
        let properties = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "PrivateCameraModel"]]
        CGImageDestinationAddImage(destination, source, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    // Only the header is under test here, not FLAC decoding or validation.
    private func flacHeader(cover: Data) -> Data {
        func be32(_ n: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: n >> $0) } }
        let mime = Array("image/jpeg".utf8)
        var picture = be32(3) + be32(mime.count) + mime + be32(0)
        picture += be32(1600) + be32(800) + be32(24) + be32(0)
        picture += be32(cover.count) + Array(cover)
        var bytes = Data("fLaC".utf8)
        bytes.append(contentsOf: [0, 0, 0, 34])
        bytes.append(Data(count: 34))
        bytes.append(0x86)
        bytes.append(contentsOf: be32(picture.count).suffix(3))
        bytes.append(contentsOf: picture)
        return bytes
    }
}
