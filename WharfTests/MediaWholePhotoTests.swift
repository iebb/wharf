import Foundation
import ImageIO
import Synchronization
import Testing
import UIKit
@testable import Wharf

/// Counts what a set of in-memory files was asked for.
private final class Probe: Sendable {
    struct State {
        var reads = 0
        var bytes = 0
        /// Reads past the first window running now, and the most at once.
        var tailRunning = 0
        var tailMostAtOnce = 0
        var tailStarted = 0
    }

    let state = Mutex(State())
    var snapshot: State { state.withLock { $0 } }
}

/// A remote file held in memory. Reads past offset 0 can be held open, to
/// look at what runs at once and to cancel one mid-read.
private struct MemorySource: ByteRangeSource {
    let data: Data
    let probe: Probe
    var tailDelay: Duration = .zero

    func read(offset: Int64, length: Int) async throws -> RangeChunk {
        let tail = offset > 0
        probe.state.withLock { state in
            state.reads += 1
            guard tail else { return }
            state.tailStarted += 1
            state.tailRunning += 1
            state.tailMostAtOnce = max(state.tailMostAtOnce, state.tailRunning)
        }
        defer { if tail { probe.state.withLock { $0.tailRunning -= 1 } } }
        if tail, tailDelay > .zero { try await Task.sleep(for: tailDelay) }
        let start = Int(min(offset, Int64(data.count)))
        let bytes = Array(data[start..<min(start + length, data.count)])
        probe.state.withLock { $0.bytes += bytes.count }
        return RangeChunk(bytes: bytes, fileSize: Int64(data.count))
    }
}

/// Remote photos with no preview of their own: read whole for one on Wi-Fi
/// when 6 MB or smaller, header only otherwise (brief, Ato 3231).
@Suite(.serialized)
struct MediaWholePhotoTests {
    enum Format: String, CaseIterable { case jpeg, png }

    /// Noise, so the file is well past the first header window.
    private static func photo(_ format: Format, side: Int = 600) throws -> Data {
        var generator = SystemRandomNumberGenerator()
        let pixels = Data((0..<side * side * 4).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let image = try #require(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = format == .png ? UIImage(cgImage: image).pngData() : UIImage(cgImage: image).jpegData(compressionQuality: 0.9)
        let encoded = try #require(data)
        #expect(encoded.count > MediaLimits.photoWindow)
        return encoded
    }

    private static func makeCache() -> MediaDetailsCache {
        MediaDetailsCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent("MediaWholePhoto-\(UUID().uuidString)"), capacity: 200 << 20)
    }

    private static func files(_ cache: MediaDetailsCache) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: cache.directory, includingPropertiesForKeys: nil)) ?? []
    }

    private static func longestSide(_ thumbnail: Data?) -> Int? {
        guard let thumbnail, let image = UIImage(data: thumbnail)?.cgImage else { return nil }
        return max(image.width, image.height)
    }

    @Test(arguments: Format.allCases)
    func smallPhotoIsReadWholeOnceOnWiFi(_ format: Format) async throws {
        let data = try Self.photo(format)
        let probe = Probe()
        let cache = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let source = MediaSourceRef.range(MemorySource(data: data, probe: probe))

        let first = try #require(await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .unmetered))
        #expect(!first.cacheHit)
        #expect(first.bytes == data.count, "the header window is read once, then only the rest")
        #expect(first.bytes <= MediaLimits.wholePhoto)
        #expect(probe.snapshot.bytes == data.count)
        let side = try #require(Self.longestSide(first.record.thumbnail))
        #expect(side <= MediaLoader.photoPixels)
        #expect(first.record.details.previewPending == nil)

        // Only the small preview is kept.
        let kept = Self.files(cache)
        #expect(Set(kept.map(\.pathExtension)) == ["json", "jpg"])
        #expect(cache.totalBytes < Int64(data.count))
        #expect(cache.totalBytes == Int64(kept.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }))

        let reads = probe.snapshot.reads
        let second = try #require(await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .unmetered))
        #expect(second.cacheHit)
        #expect(second.bytes == 0 && second.requests == 0)
        #expect(probe.snapshot.reads == reads)
        #expect(second.record.thumbnail == first.record.thumbnail)

        cache.clear()
        #expect(Self.files(cache).isEmpty)
    }

    @Test func meteredNetworkReadsTheHeaderOnlyAndFillsInOnWiFi() async throws {
        let data = try Self.photo(.png)
        let probe = Probe()
        let cache = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let source = MediaSourceRef.range(MemorySource(data: data, probe: probe))

        let metered = try #require(await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .metered))
        #expect(metered.bytes == MediaLimits.photoWindow)
        #expect(metered.record.thumbnail == nil)
        #expect(metered.record.details.previewPending == true)
        #expect(probe.snapshot.tailStarted == 0)

        // Still on cellular: from the cache, no read.
        let again = try #require(await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .metered))
        #expect(again.cacheHit && again.bytes == 0)
        #expect(probe.snapshot.bytes == MediaLimits.photoWindow)

        // On Wi-Fi the pending preview is made, then cached for good.
        let wifi = try #require(await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .unmetered))
        #expect(!wifi.cacheHit)
        #expect(wifi.record.thumbnail != nil)
        #expect(wifi.record.details.previewPending == nil)
        #expect(wifi.bytes == data.count)
        let reads = probe.snapshot.reads
        let cached = try #require(await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .unmetered))
        #expect(cached.cacheHit && cached.bytes == 0 && cached.record.thumbnail != nil)
        #expect(probe.snapshot.reads == reads)
    }

    @Test func photoOverTheCapKeepsItsPlaceholder() async throws {
        var data = try Self.photo(.png)
        data.append(Data(count: MediaLimits.wholePhoto + 1 - data.count))
        let probe = Probe()
        let cache = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let source = MediaSourceRef.range(MemorySource(data: data, probe: probe))

        let first = try #require(await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .unmetered))
        #expect(first.bytes == MediaLimits.photoWindow)
        #expect(first.record.thumbnail == nil)
        #expect(first.record.details.previewPending == nil)
        let second = try #require(await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .unmetered))
        #expect(second.cacheHit && second.bytes == 0 && second.record.thumbnail == nil)
        #expect(probe.snapshot.reads == 1)
    }

    @Test func cancelledWholeReadLeavesNoCacheEntry() async throws {
        let data = try Self.photo(.jpeg)
        let probe = Probe()
        let cache = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let source = MediaSourceRef.range(MemorySource(data: data, probe: probe, tailDelay: .seconds(30)))

        let task = Task { await MediaLoader.load(kind: .photos, source: source, key: "k", cache: cache, network: .unmetered) }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while probe.snapshot.tailStarted == 0, clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(probe.snapshot.tailStarted == 1)
        // The cell scrolled away.
        task.cancel()
        #expect(await task.value == nil)
        #expect(cache.record(for: "k") == nil)
        #expect(Self.files(cache).isEmpty)
    }

    @Test func atMostTwoWholeReadsAtOnce() async throws {
        let probe = Probe()
        let cache = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        var sources: [MediaSourceRef] = []
        for index in 0..<6 {
            sources.append(.range(MemorySource(data: try Self.photo(index % 2 == 0 ? .jpeg : .png), probe: probe, tailDelay: .milliseconds(150))))
        }
        let results = await withTaskGroup(of: MediaLoadResult?.self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask { await MediaLoader.load(kind: .photos, source: source, key: "k\(index)", cache: cache, network: .unmetered) }
            }
            return await group.reduce(into: [MediaLoadResult?]()) { $0.append($1) }
        }
        #expect(results.count == 6)
        #expect(results.allSatisfy { $0?.record.thumbnail != nil })
        #expect(probe.snapshot.tailStarted == 6)
        #expect(probe.snapshot.tailMostAtOnce <= 2)
    }
}
