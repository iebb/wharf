import Foundation
import ImageIO
import Testing
import UIKit
@testable import Wharf

/// What the Photos and Music views cost on a remote folder: generated folders
/// of 500 photos and 200 songs on the Builder-local SFTP fixture
/// (Engine/test-ios.sh, Engine/fixtures/make-media-cost-fixtures.py).
/// Skipped unless WHARF_MEDIA_COST_FIXTURES names the generated folders.
/// Figures are iOS Simulator figures over loopback, where the fixture adds
/// 10 ms per SFTP read; they are not real-network latency.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["WHARF_MEDIA_COST_FIXTURES"] != nil))
@MainActor
struct MediaRemoteCostTests {
    /// Cells on the first screen: about eight rows of four photos, or the
    /// first track rows plus what the list prepares beyond the fold.
    static let firstScreen = 30

    struct Phase: Codable {
        var milliseconds: Double
        var loads: Int
        var bytes: Int64
        var requests: Int
        var serverBytes: Int64
        var serverReads: Int
    }

    struct FolderReport: Codable {
        var environment = "iOS Simulator on an AirBuild Builder Mac; SFTP fixture on the same Mac's loopback with 10 ms per read. Not real-network latency."
        var folder: String
        var files: Int
        var folderBytes: Int64
        var smallestFile: Int64
        var perFileBudget: Int
        var listMilliseconds: Double
        var meterListedMilliseconds: Double?
        var meterFirstScreenMilliseconds: Double?
        /// List, classify, then the first screen's thumbnails and tags.
        var firstScreen: Phase
        /// Everything from the list on, every file loaded.
        var wholeFolder: Phase
        var largestFileBytes: Int
        var largestFileRequests: Int
        var largestServerFileBytes: Int64
        var withThumbnail: Int
        var withDetails: Int
        /// Photos: the month-header fill alone (MediaFolderStore.fillDates),
        /// every date with an empty cache, after the phases above.
        var dateFill: Phase?
        var dateFillWithDate: Int?
        var dateFillLargestFileBytes: Int?
    }

    struct Loaded: Sendable {
        var item: EngineItem
        var result: MediaLoadResult?
    }

    let reads = URL(fileURLWithPath: ProcessInfo.processInfo.environment["WHARF_SFTP_READ_LOG"] ?? "/nonexistent")
    let location = LocationRef.connection(UUID())

    private func sftpSpec(root: String) async throws -> EngineSpec {
        var key = ""
        do {
            _ = try await EngineClient.call(EngineRequest(op: "probe", host: "127.0.0.1", port: "2222"))
        } catch let failure as EngineFailure {
            key = failure.data?.hostKey ?? ""
        }
        return EngineSpec(kind: "sftp", root: root, host: "127.0.0.1", port: "2222", user: "fixture", pass: "fixture", hostKey: key)
    }

    /// Bytes and reads the SFTP server sent for each file of the folder,
    /// read-ahead included, once the log has stopped growing.
    private func serverReads(_ folder: String) async -> [String: (bytes: Int64, reads: Int)] {
        var size = -1
        while true {
            let now = (try? FileManager.default.attributesOfItem(atPath: reads.path)[.size] as? Int) ?? 0
            if now == size { break }
            size = now
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard let text = try? String(contentsOf: reads, encoding: .utf8) else { return [:] }
        var result: [String: (bytes: Int64, reads: Int)] = [:]
        let marker = "/MediaCost/\(folder)/"
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            guard fields.count == 3, let range = fields[0].range(of: marker), let bytes = Int64(fields[2]) else { continue }
            let name = String(fields[0][range.upperBound...])
            result[name, default: (0, 0)].bytes += bytes
            result[name, default: (0, 0)].reads += 1
        }
        return result
    }

    /// What a cell's `.task` does in MediaFolderStore.load: one MediaLoader
    /// load through the shared remote slots, then the thumbnail decoded for
    /// display. Every cell starts at once, as a screen of cells does.
    nonisolated private static func load(_ items: [EngineItem], kind: MediaKind, spec: EngineSpec, location: LocationRef,
                                         cache: MediaDetailsCache, meter: MediaReadMeter) async -> [Loaded] {
        await withTaskGroup(of: Loaded.self) { group in
            for item in items {
                group.addTask {
                    meter.loadStarted()
                    let key = MediaDetailsCache.key(location: location, path: item.path.isEmpty ? item.name : item.path,
                                                    size: item.hasSize ? item.size : nil, modTime: item.modTime)
                    let result = await MediaLoader.load(kind: kind, source: .remote(spec, name: item.name), key: key, cache: cache)
                    if let thumbnail = result?.record.thumbnail { _ = UIImage(data: thumbnail)?.preparingForDisplay() }
                    meter.loadFinished(bytes: result?.bytes ?? 0, requests: result?.requests ?? 0, cacheHit: result?.cacheHit ?? false)
                    return Loaded(item: item, result: result)
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
    }

    /// What MediaFolderStore.fillDates does: date-only reads, a few in flight.
    nonisolated private static func loadDates(_ items: [EngineItem], spec: EngineSpec, location: LocationRef,
                                              cache: MediaDetailsCache) async -> [Loaded] {
        await withTaskGroup(of: Loaded.self) { group in
            var pending = items[...]
            var running = 0
            var loaded: [Loaded] = []
            while true {
                while running < MediaLoader.dateFillWidth, let item = pending.popFirst() {
                    let key = MediaDetailsCache.key(location: location, path: item.path.isEmpty ? item.name : item.path,
                                                    size: item.hasSize ? item.size : nil, modTime: item.modTime)
                    group.addTask { Loaded(item: item, result: await MediaLoader.loadDate(source: .remote(spec, name: item.name), key: key, cache: cache)) }
                    running += 1
                }
                guard let done = await group.next() else { break }
                running -= 1
                loaded.append(done)
            }
            return loaded
        }
    }

    private static func ms(_ duration: Duration?) -> Double? {
        guard let duration else { return nil }
        return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private func measure(folder: String, kind: MediaKind, expectedFiles: Int) async throws -> FolderReport {
        let spec = try await sftpSpec(root: "MediaCost/" + folder)
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("MediaRemoteCost-\(UUID().uuidString)")
        let cache = MediaDetailsCache(directory: cacheDirectory, capacity: 200 << 20)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let meter = MediaReadMeter()
        let before = await serverReads(folder)
        #expect(before.isEmpty, "\(folder) was read before the measurement")

        let clock = ContinuousClock()
        let started = clock.now
        meter.begin(label: folder)
        // FolderView.reload: AppModel.list's request, then FolderMediaState.listed.
        let items = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: "")).data?.items ?? []
        let listedAt = clock.now
        meter.listed(items: items.count)
        let presentation = MediaClassifier.presentation(choice: .automatic, items: items, fallback: .list)
        #expect(presentation == .media(kind), "\(folder) classified as \(presentation)")
        let media = items.filter { MediaKind.of($0) == kind }
        #expect(media.count == expectedFiles)
        // The order the view draws before any details are known.
        let ordered = kind == .photos
            ? MediaOrdering.photos(media, sort: MediaSortState(), known: [:]).flatMap(\.items)
            : MediaOrdering.tracks(media, sort: MediaSortState(), known: [:])
        let screen = Array(ordered.prefix(Self.firstScreen))
        let first = await Self.load(screen, kind: kind, spec: spec, location: location, cache: cache, meter: meter)
        let firstAt = clock.now
        let afterFirst = meter.snapshot
        let serverFirst = await serverReads(folder)

        // The rest of the folder, as MediaFolderStore.fill or scrolling to the
        // end would read it; the first screen's files are cache hits.
        let all = await Self.load(ordered, kind: kind, spec: spec, location: location, cache: cache, meter: meter)
        let allAt = clock.now
        let afterAll = meter.snapshot
        let serverAll = await serverReads(folder)

        // The month-header fill on its own, with an empty cache. The server log
        // is per file and cumulative, so its figures are what this phase added.
        var dateFill: Phase?
        var dateFillWithDate: Int?
        var dateFillLargest: Int?
        if kind == .photos {
            let dateCache = MediaDetailsCache(directory: cacheDirectory.appendingPathComponent("dates"), capacity: 200 << 20)
            let fillStarted = clock.now
            let dates = await Self.loadDates(ordered, spec: spec, location: location, cache: dateCache)
            let fillMilliseconds = Self.ms(clock.now - fillStarted) ?? 0
            let serverDates = await serverReads(folder)
            var fillServerBytes: Int64 = 0
            var fillServerReads = 0
            for item in media {
                let after = serverDates[item.name] ?? (0, 0), before = serverAll[item.name] ?? (0, 0)
                fillServerBytes += after.bytes - before.bytes
                fillServerReads += after.reads - before.reads
                #expect(after.bytes - before.bytes < item.size, "\(item.name): date fill sent the whole file")
            }
            let results = dates.compactMap(\.result)
            #expect(results.count == media.count, "\(folder): \(media.count - results.count) dates never loaded")
            #expect(results.allSatisfy { !$0.cacheHit && $0.record.thumbnail == nil && $0.bytes <= MediaLimits.dateBudget })
            dateFillWithDate = results.filter { $0.record.details.date != nil }.count
            dateFillLargest = results.map(\.bytes).max() ?? 0
            dateFill = Phase(milliseconds: fillMilliseconds, loads: dates.count, bytes: results.reduce(Int64(0)) { $0 + Int64($1.bytes) },
                             requests: results.reduce(0) { $0 + $1.requests }, serverBytes: fillServerBytes, serverReads: fillServerReads)
        }

        let budget = MediaLimits.perFileBudget
        var fresh: [String: Loaded] = [:]
        for loaded in first + all where loaded.result?.cacheHit == false { fresh[loaded.item.name] = loaded }
        #expect(fresh.count == media.count, "\(folder): \(media.count - fresh.count) files never loaded")
        for item in media {
            let loaded = fresh[item.name]?.result
            let server = serverAll[item.name] ?? (0, 0)
            #expect((loaded?.bytes ?? 0) <= budget, "\(item.name): \(loaded?.bytes ?? 0) bytes over the \(budget) budget")
            #expect(Int64(loaded?.bytes ?? 0) < item.size, "\(item.name): whole file read (\(loaded?.bytes ?? 0) of \(item.size))")
            #expect(server.bytes <= Int64(budget), "\(item.name): server sent \(server.bytes) bytes, over the \(budget) budget")
            #expect(server.bytes < item.size, "\(item.name): server sent the whole file (\(server.bytes) of \(item.size))")
        }
        let records = fresh.values.compactMap { $0.result?.record }
        let withThumbnail = records.filter { $0.thumbnail != nil }.count
        let withDetails = records.filter { kind == .photos ? $0.details.date != nil : ($0.details.title != nil && $0.details.duration != nil) }.count
        #expect(withThumbnail == media.count, "\(folder): \(withThumbnail) of \(media.count) thumbnails")
        #expect(withDetails == media.count, "\(folder): \(withDetails) of \(media.count) with details")

        func total(_ server: [String: (bytes: Int64, reads: Int)]) -> (Int64, Int) {
            server.values.reduce((Int64(0), 0)) { ($0.0 + $1.bytes, $0.1 + $1.reads) }
        }
        let (firstServerBytes, firstServerReads) = total(serverFirst)
        let (allServerBytes, allServerReads) = total(serverAll)
        let folderBytes = media.reduce(Int64(0)) { $0 + $1.size }
        return FolderReport(
            folder: folder,
            files: media.count,
            folderBytes: folderBytes,
            smallestFile: media.map(\.size).min() ?? 0,
            perFileBudget: budget,
            listMilliseconds: Self.ms(listedAt - started) ?? 0,
            meterListedMilliseconds: Self.ms(afterFirst.listedAfter),
            meterFirstScreenMilliseconds: Self.ms(afterFirst.firstScreenAfter),
            firstScreen: Phase(milliseconds: Self.ms(firstAt - started) ?? 0, loads: screen.count, bytes: afterFirst.bytes,
                               requests: afterFirst.requests, serverBytes: firstServerBytes, serverReads: firstServerReads),
            wholeFolder: Phase(milliseconds: Self.ms(allAt - started) ?? 0, loads: media.count, bytes: afterAll.bytes,
                               requests: afterAll.requests, serverBytes: allServerBytes, serverReads: allServerReads),
            largestFileBytes: fresh.values.map { $0.result?.bytes ?? 0 }.max() ?? 0,
            largestFileRequests: fresh.values.map { $0.result?.requests ?? 0 }.max() ?? 0,
            largestServerFileBytes: serverAll.values.map(\.bytes).max() ?? 0,
            withThumbnail: withThumbnail,
            withDetails: withDetails,
            dateFill: dateFill,
            dateFillWithDate: dateFillWithDate,
            dateFillLargestFileBytes: dateFillLargest
        )
    }

    private func publish(_ report: FolderReport) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(report), as: UTF8.self)
        print("WHARF-MEDIA-COST " + json)
        Attachment.record(json, named: "media-cost-\(report.folder).json")
    }

    @Test func photoFolderReadsHeadersOnly() async throws {
        let report = try await measure(folder: "Photos", kind: .photos, expectedFiles: 500)
        try publish(report)
        #expect(report.wholeFolder.bytes < report.folderBytes)
        // Month headers for the whole folder cost a fraction of its thumbnails.
        #expect(report.dateFillWithDate == report.files)
        #expect((report.dateFill?.serverBytes ?? .max) < 32 << 20)
    }

    @Test func songFolderReadsHeadersOnly() async throws {
        let report = try await measure(folder: "Songs", kind: .music, expectedFiles: 200)
        try publish(report)
        #expect(report.wholeFolder.bytes < report.folderBytes)
    }

    /// A cell's load as above, with the network state injected so the fallback
    /// is deterministic.
    nonisolated private static func loadFallback(_ items: [EngineItem], spec: EngineSpec, location: LocationRef,
                                                 cache: MediaDetailsCache, network: MediaNetwork) async -> [Loaded] {
        await withTaskGroup(of: Loaded.self) { group in
            for item in items {
                group.addTask {
                    let key = MediaDetailsCache.key(location: location, path: item.path.isEmpty ? item.name : item.path,
                                                    size: item.hasSize ? item.size : nil, modTime: item.modTime)
                    let result = await MediaLoader.load(kind: .photos, source: .remote(spec, name: item.name), key: key, cache: cache, network: network)
                    return Loaded(item: item, result: result)
                }
            }
            return await group.reduce(into: [Loaded]()) { $0.append($1) }
        }
    }

    @Test func fallbackPhotosReadWholeOnWiFiAndHeadersOnlyOnCellular() async throws {
        let spec = try await sftpSpec(root: "MediaCost/Fallback")
        let items = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: "")).data?.items ?? []
        let photos = items.filter { MediaKind.of($0) == .photos }
        #expect(photos.count >= 5)
        let over = try #require(photos.first { $0.size > Int64(MediaLimits.wholePhoto) })
        let embedded = try #require(photos.first { $0.name == "IMG_0001.JPG" })
        let small = photos.filter { $0.size <= Int64(MediaLimits.wholePhoto) && $0.name != embedded.name }
        #expect(small.count >= 3)
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("MediaFallback-\(UUID().uuidString)")
        let cache = MediaDetailsCache(directory: cacheDirectory, capacity: 200 << 20)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }

        // Cellular (or Low Data Mode, or Personal Hotspot): header reads only.
        let before = await serverReads("Fallback")
        let metered = await Self.loadFallback(photos, spec: spec, location: location, cache: cache, network: .metered)
        let serverMetered = await serverReads("Fallback")
        for item in photos {
            let loaded = try #require(metered.first { $0.item.name == item.name }?.result)
            let sent = (serverMetered[item.name]?.bytes ?? 0) - (before[item.name]?.bytes ?? 0)
            #expect(loaded.bytes <= MediaLimits.photoWindow, "\(item.name): \(loaded.bytes) bytes on a metered network")
            #expect(sent < item.size, "\(item.name): the whole file on a metered network")
            #expect(item.name == embedded.name ? loaded.record.thumbnail != nil : loaded.record.thumbnail == nil)
            #expect((loaded.record.details.previewPending == true) == small.contains { $0.name == item.name }, "\(item.name)")
        }

        // Wi-Fi: the small ones are read whole, the one over the cap is not,
        // and the one with its own preview stays header-only.
        let wifi = await Self.loadFallback(photos, spec: spec, location: location, cache: cache, network: .unmetered)
        let serverWifi = await serverReads("Fallback")
        for item in small {
            let loaded = try #require(wifi.first { $0.item.name == item.name }?.result)
            #expect(!loaded.cacheHit && loaded.record.thumbnail != nil && loaded.record.details.previewPending == nil, "\(item.name)")
            #expect(loaded.bytes == Int(item.size), "\(item.name): \(loaded.bytes) of \(item.size)")
            let sent = (serverWifi[item.name]?.bytes ?? 0) - (before[item.name]?.bytes ?? 0)
            #expect(sent >= item.size, "\(item.name): server sent \(sent) of \(item.size)")
            // The metered header read plus one whole read, never two whole reads.
            #expect(sent < 2 * item.size, "\(item.name): read more than once (\(sent) of \(item.size))")
        }
        let large = try #require(wifi.first { $0.item.name == over.name }?.result)
        #expect(large.cacheHit && large.bytes == 0 && large.record.thumbnail == nil)
        let camera = try #require(wifi.first { $0.item.name == embedded.name }?.result)
        #expect(camera.cacheHit && camera.bytes == 0 && camera.record.thumbnail != nil)

        // Only the small previews are kept.
        let kept = (try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)) ?? []
        #expect(!kept.isEmpty && kept.allSatisfy { ["json", "jpg"].contains($0.pathExtension) })
        #expect(cache.totalBytes < small.reduce(Int64(0)) { $0 + $1.size })

        // A second visit comes from the cache: no further reads.
        let reads = serverWifi.values.reduce(0) { $0 + $1.reads }
        let again = await Self.loadFallback(photos, spec: spec, location: location, cache: cache, network: .unmetered)
        #expect(again.allSatisfy { $0.result?.cacheHit == true && $0.result?.bytes == 0 })
        let serverAgain = await serverReads("Fallback")
        #expect(serverAgain.values.reduce(0) { $0 + $1.reads } == reads)
    }

    /// HEIC capture dates come from the header: the Exif item iloc points at,
    /// on a metered network so no photo is read whole. The file dates fall in
    /// other months, so the month headers show which date was used.
    @Test func heicDatesComeFromHeaderReads() async throws {
        // make-media-cost-fixtures.py HEIC_PHOTOS: DateTimeOriginal, +00:00.
        let taken = ["IMG_H001.HEIC": "2025:03:14 12:00:00", "IMG_H002.HEIC": "2025:07:09 12:00:00", "IMG_H003.HEIC": "2025:11:21 12:00:00"]
        let spec = try await sftpSpec(root: "MediaCost/HEIC")
        let items = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: "")).data?.items ?? []
        let photos = items.filter { MediaKind.of($0) == .photos }
        #expect(Set(photos.map(\.name)) == Set(taken.keys))
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("MediaHEIC-\(UUID().uuidString)")
        let cache = MediaDetailsCache(directory: cacheDirectory, capacity: 200 << 20)
        let dateCache = MediaDetailsCache(directory: cacheDirectory.appendingPathComponent("dates"), capacity: 200 << 20)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(identifier: "UTC"))

        // A cell's read, then the month-header fill, each with its own empty cache.
        let before = await serverReads("HEIC")
        #expect(before.isEmpty, "HEIC was read before the measurement")
        let cells = await Self.loadFallback(photos, spec: spec, location: location, cache: cache, network: .metered)
        let afterCells = await serverReads("HEIC")
        let fills = await Self.loadDates(photos, spec: spec, location: location, cache: dateCache)
        let afterFills = await serverReads("HEIC")

        var known: [String: MediaDetails] = [:]
        var figures: [String] = []
        for item in photos {
            let want = try #require(taken[item.name].flatMap { ExifReader.parseDate($0, offset: "+00:00") })
            let modified = try #require(MediaText.modified(item))
            #expect(utc.component(.month, from: modified) != utc.component(.month, from: want), "\(item.name): file date in the Exif month")
            let cell = try #require(cells.first { $0.item.name == item.name }?.result)
            let fill = try #require(fills.first { $0.item.name == item.name }?.result)
            #expect(cell.record.details.date == want, "\(item.name): cell date \(String(describing: cell.record.details.date))")
            #expect(fill.record.details.date == want, "\(item.name): fill date \(String(describing: fill.record.details.date))")
            let cellServer = (afterCells[item.name]?.bytes ?? 0) - (before[item.name]?.bytes ?? 0)
            let fillServer = (afterFills[item.name]?.bytes ?? 0) - (afterCells[item.name]?.bytes ?? 0)
            // The first window plus the Exif item, never the image data.
            #expect(cell.bytes <= 2 * MediaLimits.photoWindow && Int64(cell.bytes) < item.size, "\(item.name): cell read \(cell.bytes) of \(item.size)")
            #expect(fill.bytes <= MediaLimits.dateBudget, "\(item.name): fill read \(fill.bytes) of \(item.size)")
            #expect(cellServer < item.size && fillServer < item.size, "\(item.name): server sent \(cellServer) and \(fillServer) of \(item.size)")
            known[item.path] = cell.record.details
            figures.append("\(item.name) size=\(item.size) cellBytes=\(cell.bytes) cellReads=\(cell.requests) cellServer=\(cellServer) fillBytes=\(fill.bytes) fillReads=\(fill.requests) fillServer=\(fillServer)")
        }
        for line in figures.sorted() { print("WHARF-HEIC-COST " + line) }
        Attachment.record(figures.sorted().joined(separator: "\n"), named: "media-cost-heic.txt")

        // Newest first by Exif date; by file date the order and months differ.
        let byExif = MediaOrdering.photos(photos, sort: MediaSortState(), known: known, calendar: utc)
        #expect(byExif.map(\.id) == ["2025-11", "2025-7", "2025-3"])
        #expect(byExif.map { $0.items.map(\.name) } == [["IMG_H003.HEIC"], ["IMG_H002.HEIC"], ["IMG_H001.HEIC"]])
        let byFile = MediaOrdering.photos(photos, sort: MediaSortState(), known: [:], calendar: utc)
        #expect(byFile.map(\.id) == ["2026-8", "2026-6", "2026-4"])

        // The fixture itself: ImageIO reads the same date from the whole file.
        for item in photos {
            let source = BoundedSource(EngineRangeSource(spec: spec, name: item.name), budget: Int(item.size) + 1)
            let data = try await MediaHeaderReader.whole(source, head: [])
            let image = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any]
            let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
            #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == taken[item.name], "\(item.name): ImageIO reads another date")
        }
    }
}
