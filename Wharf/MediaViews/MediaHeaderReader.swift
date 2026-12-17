import Darwin
import Foundation
import os
import Synchronization

enum MediaLimits {
    /// Matches the engine's readRange cap (Engine/core/rangeread.go).
    static let maxRangeBytes = 4 << 20
    /// Total any one file may cost in header reads.
    static let perFileBudget = 6 << 20
    static let photoWindow = 128 << 10
    /// Largest photo with no preview of its own that is read whole to make
    /// one, on a network that isn't expensive or constrained (brief, Ato 3231).
    static let wholePhoto = perFileBudget
    /// A capture date alone: the first read, then at most this far into the
    /// file for an Exif segment that runs past it.
    static let dateFirstRead = 16 << 10
    static let dateWindow = 64 << 10
    /// Room for a HEIF's Exif item beyond its header.
    static let dateBudget = 2 * dateWindow
    static let audioWindow = 256 << 10
    /// Largest zero-filled container rebuilt around a HEIF thumbnail.
    static let maxSparseContainer: Int64 = 96 << 20
}

struct RangeChunk: Sendable {
    var bytes: [UInt8]
    var fileSize: Int64?
}

enum MediaReadError: Error { case budget, unreadable }

protocol ByteRangeSource: Sendable {
    func read(offset: Int64, length: Int) async throws -> RangeChunk
}

/// Header spans of a file in a remote location, through the engine's readRange.
struct EngineRangeSource: ByteRangeSource {
    /// Rooted at the file's folder, like every engine file operation.
    let spec: EngineSpec
    let name: String
    var expectedSize: Int64? = nil

    func read(offset: Int64, length: Int) async throws -> RangeChunk {
        let response = try await EngineClient.call(EngineRequest(
            op: "readRange", spec: spec, path: name, maxBytes: Int64(min(length, MediaLimits.maxRangeBytes)),
            offset: offset, expectedSize: expectedSize
        ))
        guard let data = response.data else { throw MediaReadError.unreadable }
        let bytes = data.data.flatMap { Data(base64Encoded: $0) } ?? Data()
        return RangeChunk(bytes: Array(bytes.prefix(length)), fileSize: data.hasSize == true ? data.size : nil)
    }
}

/// A file on this device; only the requested span is read.
struct LocalFileSource: ByteRangeSource {
    let url: URL

    func read(offset: Int64, length: Int) async throws -> RangeChunk {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard offset < Int64(size) else { return RangeChunk(bytes: [], fileSize: Int64(size)) }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: length) ?? Data()
        return RangeChunk(bytes: Array(data), fileSize: Int64(size))
    }
}

/// Only for the player, where a file URL can also mean a security-scoped
/// Files provider. Classify lexically before touching the file. One descriptor
/// pins all bounded spans to the same revision; reject replacement or writes
/// while reading or decoding, even if the listing size/date did not change.
actor PlaybackFileSource: ByteRangeSource {
    private let url: URL
    private let handle: FileHandle
    private let revision: LocalTransferVersion

    static func ownedURL(_ url: URL) -> URL? {
        guard url.isFileURL, url.host?.isEmpty != false else { return nil }
        let path = url.path(percentEncoded: false)
        guard !path.utf8.contains(0), !path.split(separator: "/").contains("..") else { return nil }
        let roots: [(URL?, [String])] = [(URL.documentsDirectory, ["Wharf"]), (URL.temporaryDirectory, []),
                                         (SharedContainer.url, ["Wharf", "ShareInbox"])]
        for (root, allowed) in roots {
            guard let root else { continue }
            let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard path.utf8.starts(with: prefix.utf8) else { continue }
            let relative = String(path.dropFirst(prefix.count))
            guard allowed.isEmpty || allowed.contains(where: { relative.hasPrefix($0 + "/") }) else { continue }
            // Resolve only the trusted container prefix (e.g. /var). Keep
            // /private in the canonical path for O_NOFOLLOW_ANY.
            let resolved = root.withUnsafeFileSystemRepresentation { path in
                path.flatMap { Darwin.realpath($0, nil) }
            }
            guard let resolved else { return nil }
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                .appending(path: relative, directoryHint: .notDirectory)
        }
        return nil
    }

    init?(ownedURL url: URL) {
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, let revision = DownloadDestination.version(at: url),
              revision.identity.device == info.st_dev, revision.identity.inode == info.st_ino else { return nil }
        self.url = url
        self.handle = handle
        self.revision = revision
    }

    func read(offset: Int64, length: Int) throws -> RangeChunk {
        try Task.checkCancellation()
        guard offset >= 0, length > 0 else { throw MediaReadError.unreadable }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: length) ?? Data()
        return RangeChunk(bytes: Array(data), fileSize: revision.size)
    }

    func finish() -> Bool {
        try? handle.close()
        return !Task.isCancelled && DownloadDestination.version(at: url) == revision
    }
}

/// Holds every read of one file under the per-call and per-file caps and
/// counts what was fetched.
actor BoundedSource {
    let base: any ByteRangeSource
    let budget: Int
    private(set) var bytesRead = 0
    private(set) var requests = 0
    private(set) var fileSize: Int64?

    init(_ base: any ByteRangeSource, budget: Int = MediaLimits.perFileBudget) {
        self.base = base
        self.budget = budget
    }

    func read(offset: Int64, length: Int) async throws -> [UInt8] {
        if let fileSize, offset >= fileSize { return [] }
        let allowed = min(length, MediaLimits.maxRangeBytes, budget - bytesRead)
        guard allowed > 0, offset >= 0 else { throw MediaReadError.budget }
        try Task.checkCancellation()
        let chunk = try await base.read(offset: offset, length: allowed)
        requests += 1
        bytesRead += chunk.bytes.count
        if let size = chunk.fileSize { fileSize = size }
        return Array(chunk.bytes.prefix(allowed))
    }
}

struct PhotoHeader: Sendable {
    /// A standalone JPEG preview, or a sparse copy of the HEIF container
    /// that holds only its header and thumbnail item.
    var preview: Data?
    var previewIsContainer = false
    var date: Date?
    var orientation: Int?
    /// The file's first bytes, so a whole-file preview doesn't read them again.
    var head: [UInt8] = []
}

/// Plans header reads from what the first bytes say, never the whole file.
enum MediaHeaderReader {
    static func photo(_ source: BoundedSource) async throws -> PhotoHeader {
        let first = try await source.read(offset: 0, length: MediaLimits.photoWindow)
        var header = try await photo(first, source: source)
        header.head = first
        return header
    }

    /// The rest of a small file after `head`, for a photo with no preview of
    /// its own. Held in memory only; past the source's budget it throws.
    static func whole(_ source: BoundedSource, head: [UInt8]) async throws -> Data {
        var data = Data(head)
        while true {
            if let size = await source.fileSize, Int64(data.count) >= size { break }
            let chunk = try await source.read(offset: Int64(data.count), length: MediaLimits.maxRangeBytes)
            if chunk.isEmpty { break }
            data.append(contentsOf: chunk)
        }
        return data
    }

    private static func photo(_ first: [UInt8], source: BoundedSource) async throws -> PhotoHeader {
        let b = ByteView(first)
        if ExifReader.isJPEG(b) || ExifReader.isTIFF(b) {
            let exif = ExifReader.isJPEG(b) ? ExifReader.parseJPEG(first) : ExifReader.parseTIFF(first, tiffStart: 0, base: 0)
            guard let exif else { return PhotoHeader() }
            var header = PhotoHeader(date: exif.date, orientation: exif.orientation)
            if let thumbnail = exif.thumbnail, let bytes = try? await span(thumbnail, window: first, source: source),
               ExifReader.isJPEG(ByteView(bytes)) {
                header.preview = Data(bytes)
            }
            return header
        }
        guard HEIFReader.isHEIF(b) else { return PhotoHeader() }
        var window = first
        if let meta = HEIFReader.metaExtent(window), meta.end > Int64(window.count), meta.end <= Int64(MediaLimits.maxRangeBytes) {
            window += try await source.read(offset: Int64(window.count), length: Int(meta.end) - window.count)
        }
        guard let layout = HEIFReader.parse(window) else { return PhotoHeader() }
        var header = PhotoHeader()
        header.date = await heifDate(layout, window: window, source: source, limit: 256 << 10)
        let total = layout.thumbnail.reduce(Int64(0)) { $0 + $1.length }
        guard !layout.thumbnail.isEmpty, total <= ExifReader.maxThumbnailBytes,
              let end = layout.thumbnail.map(\.end).max(), end <= MediaLimits.maxSparseContainer else { return header }
        var container = Data(count: Int(max(end, Int64(window.count))))
        container.replaceSubrange(0..<window.count, with: window)
        for extent in layout.thumbnail {
            let bytes = try await span(extent, window: window, source: source)
            guard bytes.count == Int(extent.length) else { return header }
            container.replaceSubrange(Int(extent.offset)..<Int(extent.end), with: bytes)
        }
        header.preview = container
        header.previewIsContainer = true
        return header
    }

    /// The capture date only, for a whole folder's month headers: the Exif
    /// segment near the start of the file, never a preview. Nil when it isn't
    /// within `MediaLimits.dateWindow`.
    static func photoDate(_ source: BoundedSource) async throws -> Date? {
        var window = try await source.read(offset: 0, length: MediaLimits.dateFirstRead)
        let b = ByteView(window)
        if ExifReader.isJPEG(b) {
            if let date = ExifReader.parseJPEG(window)?.date { return date }
            guard let segment = ExifReader.exifSegment(window), segment.end > window.count else { return nil }
            let end = min(segment.end, MediaLimits.dateWindow)
            guard end > window.count else { return nil }
            window += try await source.read(offset: Int64(window.count), length: end - window.count)
            return ExifReader.parseJPEG(window)?.date
        }
        if ExifReader.isTIFF(b) {
            if window.count == MediaLimits.dateFirstRead {
                window += try await source.read(offset: Int64(window.count), length: MediaLimits.dateWindow - window.count)
            }
            return ExifReader.parseTIFF(window, tiffStart: 0, base: 0).date
        }
        guard HEIFReader.isHEIF(b) else { return nil }
        if let meta = HEIFReader.metaExtent(window), meta.end > Int64(window.count), meta.end <= Int64(MediaLimits.dateWindow) {
            window += try await source.read(offset: Int64(window.count), length: Int(meta.end) - window.count)
        }
        guard let layout = HEIFReader.parse(window) else { return nil }
        return await heifDate(layout, window: window, source: source, limit: MediaLimits.dateWindow)
    }

    private static func heifDate(_ layout: HEIFLayout, window: [UInt8], source: BoundedSource, limit: Int) async -> Date? {
        guard let exif = layout.exif.first, exif.length <= Int64(limit),
              let bytes = try? await span(exif, window: window, source: source),
              // An Exif item starts with the offset of its TIFF header.
              let skip = ByteView(bytes).u32(0) else { return nil }
        return ExifReader.parseTIFF(bytes, tiffStart: 4 + skip, base: exif.offset).date
    }

    static func audio(_ source: BoundedSource, fileExtension: String) async throws -> AudioTags {
        var bytes = try await source.read(offset: 0, length: MediaLimits.audioWindow)
        let fileSize = await source.fileSize
        try Task.checkCancellation()
        var tags = AudioTags()
        var audioStart = 0
        if let size = ID3Reader.tagSize(bytes) {
            // The tag plus room for the first audio frame's duration header.
            let wanted = min(size + 8192, MediaLimits.perFileBudget - 64)
            if wanted > bytes.count, fileSize.map({ Int64(bytes.count) < $0 }) ?? true {
                bytes += (try? await source.read(offset: Int64(bytes.count), length: wanted - bytes.count)) ?? []
            }
            try Task.checkCancellation()
            tags = ID3Reader.parse(bytes)
            audioStart = size
        }
        let b = ByteView(bytes)
        if FLACReader.isFLAC(b, at: audioStart) {
            var parsed = FLACReader.parse(bytes, start: audioStart)
            // On our one local descriptor include the next 4-byte block
            // header. Padding, a bad picture and a front can then fit the
            // same three follow-ups. Never expand a remote range or budget.
            let localPlayback = source.base is PlaybackFileSource
            var hops = 0
            while let needed = parsed.neededEnd, needed > bytes.count, hops < 3 {
                if localPlayback, needed > source.budget || Int64(needed) > (fileSize ?? Int64.max) { break }
                let length = needed - bytes.count + (localPlayback ? 4 : 0)
                guard let more = try? await source.read(offset: Int64(bytes.count), length: length), !more.isEmpty else { break }
                bytes += more
                parsed = FLACReader.parse(bytes, start: audioStart)
                hops += 1
            }
            tags = parsed.tags.merged(with: tags)
        } else if ISOBoxes.isISOBMFF(b) {
            tags = (await mp4(bytes, source: source)).merged(with: tags)
        } else if ["mp3", "mp2", "mpga"].contains(fileExtension.lowercased()) {
            tags.duration = MPEGAudioReader.duration(bytes, audioStart: audioStart, fileSize: fileSize)
        }
        try Task.checkCancellation()
        return tags
    }

    /// Follows top-level box sizes to moov, which may sit after the media data.
    static func mp4(_ window: [UInt8], source: BoundedSource) async -> AudioTags {
        var offset: Int64 = 0
        for _ in 0..<12 {
            let header: [UInt8]
            guard !Task.isCancelled, offset <= Int64.max - 16 else { return AudioTags() }
            if offset + 16 <= Int64(window.count) {
                header = Array(window[Int(offset)..<Int(offset) + 16])
            } else {
                guard let read = try? await source.read(offset: offset, length: 16), read.count >= 8 else { return AudioTags() }
                header = read
            }
            guard let box = ISOBoxes.box(ByteView(header), at: 0) else { return AudioTags() }
            if box.type == "moov" {
                let fileSize = await source.fileSize
                let size = box.size ?? fileSize.map { $0 - offset } ?? Int64(MediaLimits.maxRangeBytes)
                guard size >= Int64(box.headerSize), size <= Int64.max - offset else { return AudioTags() }
                let length = Int(min(size, Int64(MediaLimits.maxRangeBytes)))
                let moov: [UInt8]
                if offset + Int64(length) <= Int64(window.count) {
                    moov = Array(window[Int(offset)..<Int(offset) + length])
                } else {
                    guard let read = try? await source.read(offset: offset, length: length) else { return AudioTags() }
                    moov = read
                }
                return MP4TagReader.parseMoov(moov)
            }
            guard let size = box.size, size >= 8, size <= Int64.max - offset else { return AudioTags() }
            offset += size
        }
        return AudioTags()
    }

    private static func span(_ extent: FileExtent, window: [UInt8], source: BoundedSource) async throws -> [UInt8] {
        guard extent.offset >= 0, extent.length > 0, extent.length <= Int64(MediaLimits.maxRangeBytes) else { throw MediaReadError.unreadable }
        if extent.end <= Int64(window.count) { return Array(window[Int(extent.offset)..<Int(extent.end)]) }
        return try await source.read(offset: extent.offset, length: Int(extent.length))
    }
}

/// Bounds how many header reads run at once. Waiting for a slot ends when
/// the waiting task is cancelled, so cells that scrolled away free their place.
actor AsyncLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(_ limit: Int) { self.limit = limit }

    /// True when a slot was taken; the caller must then `release()`.
    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if running < limit { running += 1; return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in waiters.append((id, continuation)) }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        if waiters.isEmpty { running = max(0, running - 1) }
        else { waiters.removeFirst().continuation.resume(returning: true) }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    var active: Int { running }
}

/// Debug-only measurement of one folder visit: time to the first screen of
/// thumbnails and track details, and bytes fetched from the location for
/// them. Nothing here is shown to people.
final class MediaReadMeter: Sendable {
    struct Snapshot: Sendable, Equatable {
        var listedAfter: Duration?
        var firstScreenAfter: Duration?
        var bytes: Int64 = 0
        var requests = 0
        var loads = 0
        var cacheHits = 0
    }

    private struct State {
        var started = ContinuousClock.now
        var label = ""
        var items = 0
        var inFlight = 0
        var snapshot = Snapshot()
    }

    private let state = Mutex(State())
    private static let log = Logger(subsystem: "ad.neko.wharf", category: "media-meter")

    func begin(label: String) {
        state.withLock { $0 = State(started: .now, label: label) }
    }

    func listed(items: Int) {
        state.withLock { state in
            state.items = items
            state.snapshot.listedAfter = ContinuousClock.now - state.started
        }
    }

    func loadStarted() { state.withLock { $0.inFlight += 1 } }

    func loadFinished(bytes: Int, requests: Int, cacheHit: Bool) {
        let report: (State, Bool)? = state.withLock { state in
            state.inFlight = max(0, state.inFlight - 1)
            state.snapshot.bytes += Int64(bytes)
            state.snapshot.requests += requests
            state.snapshot.loads += 1
            if cacheHit { state.snapshot.cacheHits += 1 }
            guard state.inFlight == 0, state.snapshot.listedAfter != nil else { return nil }
            let first = state.snapshot.firstScreenAfter == nil
            if first { state.snapshot.firstScreenAfter = ContinuousClock.now - state.started }
            return (state, first)
        }
        #if DEBUG
        if let report {
            let (state, first) = report
            let s = state.snapshot
            Self.log.debug("""
                \(first ? "first-screen" : "idle", privacy: .public) folder=\(state.label, privacy: .private(mask: .hash)) \
                items=\(state.items) listedMs=\(Self.ms(s.listedAfter)) firstScreenMs=\(Self.ms(s.firstScreenAfter)) \
                bytes=\(s.bytes) reads=\(s.requests) loads=\(s.loads) cacheHits=\(s.cacheHits)
                """)
        }
        #else
        _ = report
        #endif
    }

    var snapshot: Snapshot { state.withLock { $0.snapshot } }

    private static func ms(_ duration: Duration?) -> Int {
        guard let duration else { return -1 }
        return Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}
