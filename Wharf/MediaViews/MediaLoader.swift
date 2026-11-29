import AVFoundation
import ImageIO
import Network
import Observation
import QuickLookThumbnailing
import Synchronization
import UIKit

/// Where a file's header is read from.
enum MediaSourceRef: Sendable {
    /// On this device: read by the system (Quick Look, ImageIO, AVFoundation).
    case local(URL)
    /// In a remote location: bounded readRange spans, or the stream bridge for a video frame.
    case remote(EngineSpec, name: String)
    /// Any other range source, read as a remote file is; for tests.
    case range(any ByteRangeSource)

    /// Spans of a file that isn't on this device.
    var rangeSource: (any ByteRangeSource)? {
        switch self {
        case .local: nil
        case .remote(let spec, let name): EngineRangeSource(spec: spec, name: name)
        case .range(let source): source
        }
    }

    var fileExtension: String {
        switch self {
        case .local(let url): url.pathExtension
        case .remote(_, let name): (name as NSString).pathExtension
        case .range: ""
        }
    }
}

/// Whether a small photo with no preview of its own may be read whole for
/// one: only on a network that isn't expensive (cellular, Personal Hotspot)
/// or constrained (Low Data Mode).
struct MediaNetwork: Sendable {
    /// nil until the first path update; false once a path is known to disallow reads.
    let unmeteredPath: @Sendable () -> Bool?

    static let system = MediaNetwork { PathWatcher.shared.unmetered }
    static let unmetered = MediaNetwork { true }
    static let metered = MediaNetwork { false }

    func allowsWholePhotos() -> Bool { unmeteredPath() == true }

    /// Only Telegram music covers wait for the initial decision. Sample the
    /// shared monitor's in-memory state; never wait for a known denied path to change.
    @MainActor
    func allowsRemoteTelegramCover(isOffline: @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(500)
        while !Task.isCancelled && !isOffline() {
            let now = clock.now
            guard now < deadline else { return false }
            if let unmetered = unmeteredPath() { return unmetered }
            do { try await clock.sleep(until: min(now + .milliseconds(20), deadline)) }
            catch { return false }
        }
        return false
    }

    /// Unmetered only once the first path update says so.
    private final class PathWatcher: @unchecked Sendable {
        static let shared = PathWatcher()
        private let monitor = NWPathMonitor()
        private let state = Mutex<Bool?>(nil)

        private init() {
            monitor.pathUpdateHandler = { [weak self] path in
                let unmetered = path.status == .satisfied && !path.isExpensive && !path.isConstrained
                self?.state.withLock { $0 = unmetered }
            }
            monitor.start(queue: DispatchQueue(label: "ad.neko.wharf.media-network"))
        }

        var unmetered: Bool? { state.withLock { $0 } }
    }
}

struct MediaLoadResult: Sendable {
    var record: MediaRecord
    var bytes: Int
    var requests: Int
    var cacheHit: Bool
}

enum MediaLoader {
    static let localSlots = AsyncLimiter(4)
    static let remoteSlots = AsyncLimiter(3)
    /// A first video frame holds a loopback stream open; keep few at once.
    static let streamSlots = AsyncLimiter(2)
    /// Whole small photos read for a preview, apart from the header slots so
    /// they never hold up a cell's header read.
    static let wholePhotoSlots = AsyncLimiter(2)
    /// Date reads a folder fill keeps in flight, leaving a remote slot for cells.
    static let dateFillWidth = 2

    static let photoPixels = 400
    static let videoPixels = 512
    static let artworkPixels = 192

    /// Cached details when there are any, else one bounded read of the file's
    /// header. A remote photo with no preview of its own and no larger than
    /// `MediaLimits.wholePhoto` is then read whole, if `network` allows, and
    /// only its preview kept. Returns nil when the task was cancelled before it
    /// got a slot or during a read, or the location couldn't be reached (that
    /// isn't cached, so it's tried again).
    @concurrent
    static func load(kind: MediaKind, source: MediaSourceRef, key: String, cache: MediaDetailsCache = .shared,
                     network: MediaNetwork = .system) async -> MediaLoadResult? {
        if var record = cache.record(for: key), record.details.dateOnly != true {
            guard record.details.previewPending == true, network.allowsWholePhotos(), let base = source.rangeSource else {
                return MediaLoadResult(record: record, bytes: 0, requests: 0, cacheHit: true)
            }
            let bounded = BoundedSource(base)
            switch await wholePreview(bounded, head: []) {
            case .cancelled: return nil
            case .retry: return MediaLoadResult(record: record, bytes: await bounded.bytesRead, requests: await bounded.requests, cacheHit: false)
            case .unreadable: record.details.previewPending = nil
            case .made(let thumbnail): record.details.previewPending = nil; record.thumbnail = thumbnail
            }
            cache.store(record, for: key)
            return MediaLoadResult(record: record, bytes: await bounded.bytesRead, requests: await bounded.requests, cacheHit: false)
        }
        let slots: AsyncLimiter
        switch (kind, source) {
        case (_, .local): slots = localSlots
        case (.videos, .remote): slots = streamSlots
        case (_, .remote), (_, .range): slots = remoteSlots
        }
        guard await slots.acquire() else { return nil }
        let produced = await produce(kind: kind, source: source, network: network)
        await slots.release()
        guard var produced else { return nil }
        if let whole = produced.whole {
            // The header slot is free again before the long read starts.
            switch await wholePreview(whole.source, head: whole.head) {
            case .cancelled: return nil
            case .retry: produced.record.details.previewPending = true
            case .unreadable: break
            case .made(let thumbnail): produced.record.thumbnail = thumbnail
            }
            produced.bytes = await whole.source.bytesRead
            produced.requests = await whole.source.requests
        }
        if produced.cacheable { cache.store(produced.record, for: key) }
        return MediaLoadResult(record: produced.record, bytes: produced.bytes, requests: produced.requests, cacheHit: false)
    }

    private enum WholePreview {
        case made(Data)
        /// Not an image ImageIO can draw, or past the budget: no preview until it changes.
        case unreadable
        /// The location dropped; still pending.
        case retry
        case cancelled
    }

    /// The rest of a small photo through its own slots, drawn down to a cell's
    /// preview. Only the preview leaves here; the file's bytes never touch disk.
    private static func wholePreview(_ source: BoundedSource, head: [UInt8]) async -> WholePreview {
        guard await wholePhotoSlots.acquire() else { return .cancelled }
        let outcome: WholePreview
        do {
            let data = try await MediaHeaderReader.whole(source, head: head)
            outcome = ThumbnailRendering.jpeg(from: data, maxPixel: photoPixels, embeddedOnly: false, orientation: nil).map(WholePreview.made) ?? .unreadable
        } catch {
            outcome = error is CancellationError || Task.isCancelled ? .cancelled : isPermanent(error) ? .unreadable : .retry
        }
        await wholePhotoSlots.release()
        return outcome
    }

    /// The size of a photo with no preview that may be read whole: no larger
    /// than `MediaLimits.wholePhoto`, within the budget left, and in a format
    /// ImageIO knows from the first bytes. Nil for any other.
    private static func wholeReadSize(_ source: BoundedSource, head: [UInt8]) async -> Int64? {
        let size = await source.fileSize ?? (head.count < MediaLimits.photoWindow ? Int64(head.count) : nil)
        let left = source.budget - (await source.bytesRead)
        guard let size, size > 0, size <= Int64(MediaLimits.wholePhoto), size - Int64(head.count) <= Int64(left),
              let image = CGImageSourceCreateWithData(Data(head) as CFData, nil),
              CGImageSourceGetType(image) != nil else { return nil }
        return size
    }

    /// A photo's capture date only, for the month headers of a whole folder:
    /// a small header read through the same slots, no thumbnail. Cached as
    /// date-only, so a cell still makes its own read. Nil as for `load`.
    @concurrent
    static func loadDate(source: MediaSourceRef, key: String, cache: MediaDetailsCache = .shared) async -> MediaLoadResult? {
        if let details = cache.details(for: key, touch: false) {
            return MediaLoadResult(record: MediaRecord(details: details), bytes: 0, requests: 0, cacheHit: true)
        }
        let slots: AsyncLimiter
        if case .local = source { slots = localSlots } else { slots = remoteSlots }
        guard await slots.acquire() else { return nil }
        var details = MediaDetails(dateOnly: true)
        var bytes = 0, requests = 0, cacheable = true
        switch source {
        case .local(let url):
            details.date = imageDate(url)
        case .remote, .range:
            guard let base = source.rangeSource else { break }
            let bounded = BoundedSource(base, budget: MediaLimits.dateBudget)
            do {
                details.date = try await MediaHeaderReader.photoDate(bounded)
            } catch {
                if error is CancellationError { await slots.release(); return nil }
                cacheable = isPermanent(error)
            }
            bytes = await bounded.bytesRead
            requests = await bounded.requests
        }
        await slots.release()
        let record = MediaRecord(details: details)
        if cacheable { cache.store(record, for: key) }
        return MediaLoadResult(record: record, bytes: bytes, requests: requests, cacheHit: false)
    }

    private struct Produced {
        var record: MediaRecord
        var bytes = 0
        var requests = 0
        var cacheable = true
        /// A photo to read whole next, outside the header slot.
        var whole: (source: BoundedSource, head: [UInt8])?
    }

    private static func produce(kind: MediaKind, source: MediaSourceRef, network: MediaNetwork) async -> Produced? {
        switch source {
        case .local(let url):
            return await local(kind: kind, url: url)
        case .remote, .range:
            if kind == .videos {
                guard case .remote(let spec, let name) = source else { return Produced(record: MediaRecord(details: MediaDetails())) }
                return await remoteVideo(spec: spec, name: name)
            }
            guard let base = source.rangeSource else { return nil }
            let bounded = BoundedSource(base)
            var produced = Produced(record: MediaRecord(details: MediaDetails()))
            do {
                switch kind {
                case .photos:
                    let header = try await MediaHeaderReader.photo(bounded)
                    produced.record.details.date = header.date
                    produced.record.thumbnail = header.preview.flatMap {
                        ThumbnailRendering.jpeg(from: $0, maxPixel: photoPixels, embeddedOnly: header.previewIsContainer, orientation: header.orientation)
                    }
                    if produced.record.thumbnail == nil, let size = await wholeReadSize(bounded, head: header.head) {
                        if size <= Int64(header.head.count) {
                            // Already all here: no further read.
                            produced.record.thumbnail = ThumbnailRendering.jpeg(from: Data(header.head), maxPixel: photoPixels, embeddedOnly: false, orientation: nil)
                        } else if network.allowsWholePhotos() {
                            produced.whole = (bounded, header.head)
                        } else {
                            produced.record.details.previewPending = true
                        }
                    }
                case .music:
                    let tags = try await MediaHeaderReader.audio(bounded, fileExtension: source.fileExtension)
                    produced.record.details = MediaDetails(tags)
                    produced.record.thumbnail = MusicArtwork.thumbnail(tags.artwork, pixels: artworkPixels)
                case .videos:
                    break
                }
            } catch {
                // A file that can't be found or read keeps its placeholder until
                // it changes; a dropped connection or cancellation is retried later.
                if error is CancellationError { return nil }
                produced.cacheable = Self.isPermanent(error)
            }
            produced.bytes = await bounded.bytesRead
            produced.requests = await bounded.requests
            return produced
        }
    }

    static func isPermanent(_ error: Error) -> Bool {
        if let failure = error as? EngineFailure { return ["notfound", "denied", "unsupported"].contains(failure.code) }
        return error is MediaReadError
    }

    private static func local(kind: MediaKind, url: URL) async -> Produced {
        var record = MediaRecord(details: MediaDetails())
        switch kind {
        case .photos:
            record.thumbnail = await systemThumbnail(url, pixels: photoPixels)
            record.details.date = imageDate(url)
        case .videos:
            record.thumbnail = await systemThumbnail(url, pixels: videoPixels)
            record.details.duration = await duration(AVURLAsset(url: url))
        case .music:
            let asset = AVURLAsset(url: url)
            let metadata = await SongMetadata.load(from: asset)
            // Track and disc numbers come from the same header; SongMetadata
            // reads only the common keys.
            let tags = (try? await MediaHeaderReader.audio(BoundedSource(LocalFileSource(url: url)), fileExtension: url.pathExtension)) ?? AudioTags()
            var details = MediaDetails(tags)
            details.title = AudioTags.cleaned(metadata.title) ?? details.title
            details.artist = AudioTags.cleaned(metadata.artist) ?? details.artist
            details.album = AudioTags.cleaned(metadata.album) ?? details.album
            details.duration = await duration(asset) ?? details.duration
            record.details = details
            record.thumbnail = MusicArtwork.thumbnail(metadata.artwork, pixels: artworkPixels)
                ?? MusicArtwork.thumbnail(tags.artwork, pixels: artworkPixels)
        }
        return Produced(record: record)
    }

    /// First frame and duration through the loopback range bridge: AVFoundation
    /// asks for the header and first sample only, never a copy of the file.
    private static func remoteVideo(spec: EngineSpec, name: String) async -> Produced? {
        guard !Task.isCancelled else { return nil }
        let stream: StreamSession
        do { stream = try await StreamSession.open(spec: spec, path: name) }
        catch { return isPermanent(error) ? Produced(record: MediaRecord(details: MediaDetails())) : nil }
        let asset = AVURLAsset(url: stream.url)
        var record = MediaRecord(details: MediaDetails())
        record.details.duration = await duration(asset)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: videoPixels, height: videoPixels)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        if let frame = try? await generator.image(at: .zero).image {
            record.thumbnail = ThumbnailRendering.jpeg(frame, orientation: nil)
        }
        let stats = await stream.stats()
        await stream.close()
        let failedToRead = record.thumbnail == nil && record.details.duration == nil && stats?.code?.isEmpty == false
        return Produced(record: record, bytes: Int(stats?.bytes ?? 0), requests: Int(stats?.requests ?? 0), cacheable: !failedToRead)
    }

    private static func duration(_ asset: AVURLAsset) async -> Double? {
        guard let time = try? await asset.load(.duration) else { return nil }
        let seconds = time.seconds
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    private static func systemThumbnail(_ url: URL, pixels: Int) async -> Data? {
        let side = CGFloat(pixels)
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: 1, representationTypes: .thumbnail)
        guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return nil }
        return ThumbnailRendering.jpeg(representation.cgImage, orientation: nil)
    }

    /// ImageIO reads only the header for properties.
    private static func imageDate(_ url: URL) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let text = (exif[kCGImagePropertyExifDateTimeOriginal] ?? exif[kCGImagePropertyExifDateTimeDigitized]) as? String else { return nil }
        return ExifReader.parseDate(text, offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String)
    }
}

extension MediaDetails {
    init(_ tags: AudioTags) {
        self.init(duration: tags.duration, title: tags.title, artist: tags.artist, album: tags.album,
                  albumArtist: tags.albumArtist, track: tags.track, disc: tags.disc, year: tags.year)
    }
}

enum ThumbnailRendering {
    /// `embeddedOnly`: use the thumbnail stored in the container and never
    /// decode the main image (a sparse HEIF holds only its thumbnail).
    static func jpeg(from data: Data, maxPixel: Int, embeddedOnly: Bool, orientation: Int?) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if embeddedOnly { options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = false }
        else { options[kCGImageSourceCreateThumbnailFromImageAlways] = true }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return jpeg(image, orientation: orientation)
    }

    /// EXIF previews are stored unrotated; draw them the way the photo is shown.
    static func jpeg(_ image: CGImage, orientation: Int?) -> Data? {
        let oriented = UIImage(cgImage: image, scale: 1, orientation: uiOrientation(orientation))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: oriented.size, format: format).jpegData(withCompressionQuality: 0.8) { _ in
            oriented.draw(in: CGRect(origin: .zero, size: oriented.size))
        }
    }

    static func uiOrientation(_ exif: Int?) -> UIImage.Orientation {
        switch exif {
        case 2: .upMirrored
        case 3: .down
        case 4: .downMirrored
        case 5: .leftMirrored
        case 6: .right
        case 7: .rightMirrored
        case 8: .left
        default: .up
        }
    }
}

/// One cell's thumbnail and details; cells observe only their own slot.
@MainActor @Observable
final class MediaSlot {
    var thumbnail: UIImage?
    var details: MediaDetails?
    @ObservationIgnored var finished = false
    @ObservationIgnored var loading = false
}

struct TelegramMusicArtworkTaskID: Hashable {
    let session: TelegramBrowseSession
    let path: String
    let artworkKey: String
    let revision: Int
}

/// Thumbnails and details for the folder on screen. Cells load their own
/// slot as they appear; nothing is read for cells that never show.
@MainActor @Observable
final class MediaFolderStore {
    @ObservationIgnored private var slots: [String: MediaSlot] = [:]
    @ObservationIgnored private var browseSession: TelegramBrowseSession?
    private var musicArtworkRevision = 0
    /// Details known so far by item path, for sorting and month headers.
    @ObservationIgnored private(set) var known: [String: MediaDetails] = [:]
    @ObservationIgnored let meter = MediaReadMeter()
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var location: LocationRef = .local
    @ObservationIgnored private var path = ""
    @ObservationIgnored private var fillTask: Task<Void, Never>?
    /// Bumped when a background read of the whole folder has finished.
    private(set) var revision = 0

    func begin(model: AppModel, location: LocationRef, path: String) {
        if self.location != location || self.path != path {
            slots = [:]
            known = [:]
            cancelFill()
        }
        let session = model.telegramBrowseSession(location)
        if self.location != location || self.path != path || browseSession != session {
            clearTelegramMusicArtwork()
        }
        browseSession = session
        self.model = model
        self.location = location
        self.path = path
        meter.begin(label: FolderViewStore.folderKey(location, path: path))
    }

    private var isTelegram: Bool { model?.isTelegram(location) ?? false }

    func key(for item: EngineItem, kind: MediaKind = .photos) -> String {
        if kind == .music { return FileRef(item, location: location, directory: path).musicCacheKey }
        return MediaDetailsCache.key(location: location, path: item.path.isEmpty ? item.name : item.path,
                              size: item.hasSize ? item.size : nil, modTime: item.modTime)
    }

    /// Details already on this device, read before the view is drawn so its
    /// order and month headers don't change under the reader.
    func prepare(_ items: [EngineItem], kind: MediaKind) async {
        guard !isTelegram else { return }
        let pending = items.filter { MediaKind.of($0) == kind && known[$0.path] == nil }.map { ($0.path, key(for: $0, kind: kind)) }
        guard !pending.isEmpty else { return }
        let found = await Task.detached(priority: .userInitiated) {
            var result: [String: MediaDetails] = [:]
            for (path, key) in pending {
                if let details = MediaDetailsCache.shared.details(for: key, touch: false) { result[path] = details }
            }
            return result
        }.value
        known.merge(found) { current, _ in current }
    }

    func slot(for item: EngineItem) -> MediaSlot {
        if let slot = slots[item.path] { return slot }
        let slot = MediaSlot()
        slot.details = known[item.path]
        slots[item.path] = slot
        return slot
    }

    func telegramMusicArtworkTaskID(for item: EngineItem) -> TelegramMusicArtworkTaskID? {
        guard let browseSession, let artworkKey = item.audio?.artworkKey else { return nil }
        return TelegramMusicArtworkTaskID(session: browseSession, path: item.path, artworkKey: artworkKey, revision: musicArtworkRevision)
    }

    func clearTelegramMusicArtwork() {
        musicArtworkRevision += 1
    }

    func loadTelegramMusicArtwork(_ item: EngineItem, id: TelegramMusicArtworkTaskID) async -> UIImage? {
        guard let model, telegramMusicArtworkTaskID(for: item) == id else { return nil }
        let image = await model.telegramMusicCover(location: location, directory: path, item: item, session: id.session)
        guard !Task.isCancelled, telegramMusicArtworkTaskID(for: item) == id,
              model.telegramBrowseSession(location) == id.session else { return nil }
        return image
    }

    func load(_ item: EngineItem, kind: MediaKind) async {
        guard let model else { return }
        // Telegram Music takes its tags from the row and has an independent,
        // visibility-scoped cover task; never fall through to a track reader.
        if isTelegram && kind == .music { return }
        let slot = slot(for: item)
        guard !slot.finished, !slot.loading else { return }
        slot.loading = true
        defer { slot.loading = false }
        meter.loadStarted()
        if isTelegram {
            let image = await model.telegramThumbnail(location: location, directory: path, item: item)
            meter.loadFinished(bytes: 0, requests: 0, cacheHit: false)
            if let image { slot.thumbnail = image }
            slot.finished = image != nil
            return
        }
        guard let spec = try? model.spec(for: location, directory: path) else {
            meter.loadFinished(bytes: 0, requests: 0, cacheHit: false)
            return
        }
        let source: MediaSourceRef = spec.kind == "local"
            ? .local(URL(fileURLWithPath: spec.root, isDirectory: true).appendingPathComponent(item.name))
            : .remote(spec, name: item.name)
        let result = await MediaLoader.load(kind: kind, source: source, key: key(for: item, kind: kind))
        meter.loadFinished(bytes: result?.bytes ?? 0, requests: result?.requests ?? 0, cacheHit: result?.cacheHit ?? false)
        guard let result else { return }
        known[item.path] = result.record.details
        // A cell's own read can land after the folder fill has redrawn; if its
        // capture date replaces the file date, redraw so the photo moves month.
        if kind == .photos, fillTask == nil, result.record.details.date != nil,
           result.record.details.date != MediaText.modified(item) { revision += 1 }
        let thumbnail = result.record.thumbnail
        let image = thumbnail == nil ? nil : await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let thumbnail else { return nil }
            return UIImage(data: thumbnail)?.preparingForDisplay()
        }.value
        slot.details = result.record.details
        slot.thumbnail = image
        // A photo waiting for Wi-Fi tries again when its cell next appears.
        slot.finished = result.record.details.previewPending != true
    }

    /// Reads the rest of the folder when a sort or grouping needs every
    /// track's tags, or every photo's date for month headers. Still bounded
    /// per file and by the shared slot limits.
    func fill(_ items: [EngineItem], kind: MediaKind) {
        let missing = items.filter { MediaKind.of($0) == kind && known[$0.path] == nil }
        guard fillTask == nil, !missing.isEmpty, !isTelegram else { return }
        fillTask = Task { [weak self] in
            if kind == .photos {
                await self?.fillDates(missing)
            } else {
                await withTaskGroup(of: Void.self) { group in
                    for item in missing {
                        group.addTask { await self?.load(item, kind: kind) }
                    }
                }
            }
            guard let self, !Task.isCancelled else { return }
            fillTask = nil
            revision += 1
        }
    }

    /// Dates only, a few at a time, so cells on screen aren't queued for
    /// their slots behind the whole folder.
    private func fillDates(_ items: [EngineItem]) async {
        guard let model, let spec = try? model.spec(for: location, directory: path) else { return }
        var pending = items[...]
        await withTaskGroup(of: (path: String, details: MediaDetails?).self) { group in
            var running = 0
            while !Task.isCancelled {
                while running < MediaLoader.dateFillWidth, let item = pending.popFirst() {
                    let source: MediaSourceRef = spec.kind == "local"
                        ? .local(URL(fileURLWithPath: spec.root, isDirectory: true).appendingPathComponent(item.name))
                        : .remote(spec, name: item.name)
                    let key = self.key(for: item)
                    group.addTask { (item.path, await MediaLoader.loadDate(source: source, key: key)?.record.details) }
                    running += 1
                }
                guard let done = await group.next() else { break }
                running -= 1
                // A cell's full read may have landed first; keep it.
                if let details = done.details, known[done.path] == nil { known[done.path] = details }
            }
        }
    }

    func cancelFill() {
        fillTask?.cancel()
        fillTask = nil
    }
}
