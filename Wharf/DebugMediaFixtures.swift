#if DEBUG
import Accelerate
import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WharfTelegram

/// Synthetic media for opt-in simulator checks. Nothing
/// here ships in a release build.
enum DebugMediaFixtures {
    static func make(in folder: URL) async {
        let video = folder.appendingPathComponent("Harbour Walk.mp4")
        if !FileManager.default.fileExists(atPath: video.path) { try? await writeVideo(to: video) }
        // The long title checks wrapping in Now Playing at accessibility sizes.
        for (name, title, frequency) in [
            ("Morning Tide.m4a", "Morning Tide", 440.0),
            ("Evening Tide.m4a", "Evening Tide", 330.0),
            ("Slow Tide.m4a", "The Slow Tide Coming In Over the Harbour Wall at First Light", 262.0),
        ] {
            let url = folder.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) { try? await writeAudio(to: url, title: title, frequency: frequency) }
        }
        // Matroska header followed by filler: AVFoundation doesn't play MKV.
        let mkv = folder.appendingPathComponent("Night Swim.mkv")
        if !FileManager.default.fileExists(atPath: mkv.path) {
            var data = Data([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01, 0x42, 0xF7, 0x81, 0x01, 0x42, 0x82, 0x88])
            data.append(contentsOf: Array("matroska".utf8))
            data.append(Data(count: 64 * 1024))
            try? data.write(to: mkv)
        }
        let image = folder.appendingPathComponent("Pier.png")
        if !FileManager.default.fileExists(atPath: image.path) {
            let rendered = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800)).pngData { context in
                UIColor(red: 0.12, green: 0.35, blue: 0.6, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
                UIColor(red: 0.85, green: 0.75, blue: 0.55, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 520, width: 1200, height: 280))
                UIColor.white.setFill()
                context.fill(CGRect(x: 520, y: 300, width: 160, height: 260))
            }
            try? rendered.write(to: image)
        }
    }

    /// Folders for the Photos, Videos and Music views: dated photos across
    /// three months, clips of different lengths, two tagged albums with
    /// artwork plus an untagged track, a mixed folder and one with no media.
    static func makeMediaFolders(in root: URL) async {
        let manager = FileManager.default
        func folder(_ name: String) -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try? manager.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func missing(_ url: URL) -> Bool { !manager.fileExists(atPath: url.path) }

        let photos = folder("Harbour Photos")
        let palette: [(UIColor, UIColor)] = [
            (.systemBlue, .systemTeal), (.systemOrange, .systemYellow), (.systemIndigo, .systemPink),
            (.systemGreen, .systemMint), (.systemRed, .systemOrange), (.systemCyan, .systemBlue),
        ]
        // Taken dates differ from the files' own dates, so month headers show
        // whether EXIF was read.
        for index in 0..<14 {
            let month = [9, 9, 9, 9, 10, 10, 10, 10, 10, 11, 11, 11, 11, 11][index]
            let day = 2 + index * 2
            let name = String(format: "IMG_%04d.jpg", 4100 + index)
            let url = photos.appendingPathComponent(name)
            guard missing(url) else { continue }
            let colours = palette[index % palette.count]
            let taken = String(format: "2026:%02d:%02d %02d:%02d:00", month, day, 8 + index % 10, index * 4 % 60)
            writePhoto(to: url, size: index % 3 == 0 ? CGSize(width: 900, height: 1200) : CGSize(width: 1200, height: 900),
                       colours: colours, label: "\(index + 1)", taken: taken)
        }
        let photoOthers = folder("Harbour Photos/Edits")
        let edit = photoOthers.appendingPathComponent("IMG_4100 edit.jpg")
        if missing(edit) { writePhoto(to: edit, size: CGSize(width: 800, height: 800), colours: (.systemGray, .white), label: "E", taken: nil) }
        let captions = photos.appendingPathComponent("Captions.txt")
        if missing(captions) { try? Data("Harbour walk, autumn 2026.\n".utf8).write(to: captions) }

        let videos = folder("Harbour Videos")
        for (name, seconds, hue) in [("Breakwater.mp4", 4, 0.55), ("Ferry Crossing.mov", 9, 0.08),
                                     ("Gulls at Dusk.mp4", 17, 0.75), ("Tide Turning.mp4", 65, 0.35)] {
            let url = videos.appendingPathComponent(name)
            if missing(url) { try? await writeClip(to: url, seconds: seconds, hue: hue) }
        }

        let music = folder("Harbour Music")
        let albums: [(album: String, artist: String, hue: CGFloat, tracks: [(String, Double, Int)])] = [
            ("Harbour Lights", "The Moorings", 0.58, [("Lantern Row", 440, 90), ("Slipway", 392, 24), ("Last Ferry Home", 349, 42)]),
            ("Low Water", "Saltmarsh", 0.08, [("Mudflats", 294, 28), ("Heron", 330, 36), ("Turn of the Tide", 262, 47)]),
        ]
        for entry in albums {
            let artwork = albumArt(title: entry.album, hue: entry.hue)
            for (number, track) in entry.tracks.enumerated() {
                let url = music.appendingPathComponent(String(format: "%02d %@.m4a", number + 1, track.0))
                guard missing(url) else { continue }
                try? await writeAudio(to: url, seconds: track.2, frequency: track.1, tags: [
                    tag(.commonIdentifierTitle, track.0 as NSString),
                    tag(.commonIdentifierArtist, entry.artist as NSString),
                    tag(.commonIdentifierAlbumName, entry.album as NSString),
                    tag(.commonIdentifierArtwork, artwork as NSData, dataType: kCMMetadataBaseDataType_JPEG as String),
                ])
            }
        }
        // No tags and no artwork: the row shows the file name exactly.
        let untagged = music.appendingPathComponent("untitled take 3.m4a")
        if missing(untagged) { try? await writeAudio(to: untagged, seconds: 19, frequency: 523, tags: []) }

        let lyrics = folder("Player Lyrics Check")
        let timedTrack = lyrics.appendingPathComponent("Lantern Row.m4a")
        if missing(timedTrack) {
            let artwork = albumArt(title: "Harbour Lights", hue: 0.58)
            try? await writeAudio(to: timedTrack, seconds: 72, frequency: 440, tags: [
                tag(.commonIdentifierTitle, "Lantern Row" as NSString),
                tag(.commonIdentifierArtist, "Wharf Test Tones" as NSString),
                tag(.commonIdentifierArtwork, artwork as NSData, dataType: kCMMetadataBaseDataType_JPEG as String),
            ])
        }
        let timedLyrics = lyrics.appendingPathComponent("Lantern Row.lrc")
        if missing(timedLyrics) {
            try? Data("""
            [00:00.00]Harbour lights are coming on
            [00:05.00]First rope against the rail
            [00:10.00]Last feet on the gangway
            [00:15.00]A bell above the water
            [00:20.00]Mist crosses the first light
            [00:25.00]The tide turns in the dark
            [00:30.00]A boat clears the point
            [00:35.00]Blue lantern at thirty-five
            [00:40.00]A quiet stretch of water
            [00:45.00]Amber beacon at forty-five
            [00:50.00]Another light above the pier
            [00:55.00]The last line drifts away
            [01:00.00]Waves settle under the quay
            [01:05.00]The harbour falls quiet
            """.utf8).write(to: timedLyrics, options: .atomic)
        }
        let noLyricsTrack = lyrics.appendingPathComponent("Untitled Test Tone.m4a")
        if missing(noLyricsTrack) { try? await writeAudio(to: noLyricsTrack, seconds: 30, frequency: 330, tags: []) }

        let mixed = folder("Mixed Folder")
        for index in 0..<3 {
            let url = mixed.appendingPathComponent("Snapshot \(index + 1).jpg")
            if missing(url) { writePhoto(to: url, size: CGSize(width: 1000, height: 750), colours: palette[index], label: "M\(index + 1)", taken: "2026:10:1\(index) 12:00:00") }
        }
        let mixedClip = mixed.appendingPathComponent("Short Clip.mp4")
        if missing(mixedClip) { try? await writeClip(to: mixedClip, seconds: 6, hue: 0.9) }
        let mixedTrack = mixed.appendingPathComponent("Voice Memo.m4a")
        if missing(mixedTrack) { try? await writeAudio(to: mixedTrack, seconds: 12, frequency: 220, tags: []) }
        for name in ["Notes.txt", "Plan.txt"] {
            let url = mixed.appendingPathComponent(name)
            if missing(url) { try? Data("\(name)\n".utf8).write(to: url) }
        }

        let documents = folder("Documents Only")
        for name in ["Invoice.txt", "Letter.txt", "Readme.txt", "Todo.txt"] {
            let url = documents.appendingPathComponent(name)
            if missing(url) { try? Data("\(name)\n".utf8).write(to: url) }
        }
        _ = folder("Documents Only/Archive")
    }

    private static func tag(_ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol, dataType: String? = nil) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value
        if let dataType { item.dataType = dataType }
        return item
    }

    /// A JPEG with EXIF DateTimeOriginal (nil writes none).
    private static func writePhoto(to url: URL, size: CGSize, colours: (UIColor, UIColor), label: String, taken: String?) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [colours.0.cgColor, colours.1.cgColor] as CFArray, locations: [0, 1])!
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            UIColor.white.withAlphaComponent(0.85).setFill()
            cg.fillEllipse(in: CGRect(x: size.width * 0.62, y: size.height * 0.12, width: size.width * 0.2, height: size.width * 0.2))
            UIColor.black.withAlphaComponent(0.25).setFill()
            cg.fill(CGRect(x: 0, y: size.height * 0.72, width: size.width, height: size.height * 0.28))
            let font = UIFont.systemFont(ofSize: size.height * 0.22, weight: .heavy)
            (label as NSString).draw(at: CGPoint(x: size.width * 0.08, y: size.height * 0.08),
                                     withAttributes: [.font: font, .foregroundColor: UIColor.white])
        }
        guard let cgImage = image.cgImage,
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.8]
        if let taken {
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: taken, kCGImagePropertyExifDateTimeDigitized: taken]
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFDateTime: taken, kCGImagePropertyTIFFModel: "Wharf Fixture"]
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        CGImageDestinationFinalize(destination)
    }

    static func albumArt(title: String, hue: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        // One genuinely large, embedded JPEG and one intentionally small
        // one, both drawn from the same 400-point layout at export time.
        format.scale = title == "Harbour Lights" ? 3 : 1
        format.opaque = true
        let side: CGFloat = 400
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor(hue: hue, saturation: 0.7, brightness: 0.55, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            UIColor(hue: hue, saturation: 0.4, brightness: 0.95, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 90, y: 60, width: 220, height: 220))
            let font = UIFont.systemFont(ofSize: 40, weight: .bold)
            (title as NSString).draw(in: CGRect(x: 24, y: 300, width: side - 48, height: 90),
                                     withAttributes: [.font: font, .foregroundColor: UIColor.white])
        }
    }

    /// H.264 at 10 fps, drawn with Core Graphics so long clips stay quick to make.
    private static func writeClip(to url: URL, seconds: Int, hue: CGFloat) async throws {
        let width = 480, height = 270, fps: Int32 = 10
        let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mov" ? .mov : .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let frames = seconds * Int(fps)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                let progress = CGFloat(frame) / CGFloat(max(frames - 1, 1))
                context.setFillColor(UIColor(hue: hue, saturation: 0.6, brightness: 0.7, alpha: 1).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(UIColor(hue: hue, saturation: 0.5, brightness: 0.35, alpha: 1).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height * 2 / 5))
                context.setFillColor(UIColor.white.cgColor)
                context.fillEllipse(in: CGRect(x: 20 + progress * CGFloat(width - 80), y: CGFloat(height) * 0.6, width: 40, height: 40))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    private static func writeVideo(to url: URL) async throws {
        let width = 640, height = 360, fps: Int32 = 30, frames = 12 * Int(fps)
        // Reuse the static sky and the sea's 40-pixel repeating pattern rather
        // than evaluating all 83 million pixels in a debug Swift loop.
        func pixel(_ blue: Int, _ green: Int, _ red: Int) -> UInt32 {
            (0xff000000 | UInt32(red) << 16 | UInt32(green) << 8 | UInt32(blue)).littleEndian
        }
        let horizon = height * 3 / 5
        let sky = (0..<horizon).map { y in
            Array(repeating: pixel(200 - y / 3, 140 + y / 4, 60), count: width)
        }
        let sea = (0..<(width + 40)).map { pixel(150, 90, 20 + $0 % 40) }
        let sunlight = pixel(120, 220, 255)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            func row(_ y: Int) -> UnsafeMutablePointer<UInt32> {
                (base + y * stride).assumingMemoryBound(to: UInt32.self)
            }
            for y in 0..<horizon {
                row(y).update(from: sky[y], count: width)
            }
            sea.withUnsafeBufferPointer { pattern in
                let start = pattern.baseAddress! + (frame * 3) % 40
                for y in horizon..<height { row(y).update(from: start, count: width) }
            }
            // Preserve the strict radius test, including clipping at each edge.
            let sun = (frame * 2) % width
            for y in 61...119 {
                let pixels = row(y)
                for x in max(0, sun - 29)..<min(width, sun + 30) {
                    if (x - sun) * (x - sun) + (y - 90) * (y - 90) < 900 { pixels[x] = sunlight }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    private static func writeAudio(to url: URL, title: String, frequency: Double) async throws {
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        let artistItem = AVMutableMetadataItem()
        artistItem.identifier = .commonIdentifierArtist
        artistItem.value = "Wharf Test Tones" as NSString
        try await writeAudio(to: url, seconds: 90, frequency: frequency, tags: [titleItem, artistItem])
    }

    static func writeAudio(to url: URL, seconds: Int, frequency: Double, tags: [AVMetadataItem]) async throws {
        let raw = url.deletingPathExtension().appendingPathExtension("raw.m4a")
        try? FileManager.default.removeItem(at: raw)
        defer { try? FileManager.default.removeItem(at: raw) }
        let rate = 44_100.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        do {
            let file = try AVAudioFile(forWriting: raw, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
            ])
            defer { file.close() }
            // Vectorize the original swelling sine in one-second blocks. The two
            // stereo channels are identical, and the swell spans block boundaries.
            let chunk = AVAudioFrameCount(rate)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk)!
            buffer.frameLength = chunk
            let channels = buffer.floatChannelData!
            let offsets = (0..<Int(chunk)).map { Double($0) / rate }
            for second in 0..<seconds {
                try Task.checkCancellation()
                let time = vDSP.add(Double(second), offsets)
                let swell = vDSP.add(0.5, vDSP.multiply(0.5, vForce.sin(vDSP.multiply(0.7, time))))
                let tone = vForce.sin(vDSP.multiply(2 * Double.pi * frequency, time))
                let samples = vDSP.multiply(vDSP.multiply(0.15, swell), tone)
                vDSP_vdpsp(samples, 1, channels[0], 1, vDSP_Length(chunk))
                channels[1].update(from: channels[0], count: Int(chunk))
                try file.write(from: buffer)
            }
        }
        // AVAudioFile already produced AAC in an M4A container. Only tagged
        // tracks need the extra AVFoundation passthrough export.
        if tags.isEmpty {
            try FileManager.default.moveItem(at: raw, to: url)
            return
        }
        let asset = AVURLAsset(url: raw)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw CocoaError(.fileWriteUnknown)
        }
        export.metadata = tags
        try await export.export(to: url, as: .m4a)
    }
}

#if targetEnvironment(simulator)
/// A local-only player entry for native captures. No connection is installed
/// in the regular app model, and both the stream and thumbnail are injected.
enum DebugSongSample: String, Sendable {
    case tagged, filename, untagged

    static let launch = ProcessInfo.processInfo.environment["WHARF_SAMPLE_SONG"].flatMap(DebugSongSample.init(rawValue:))

    var name: String { self == .filename ? "East,西 - Night-Train.m4a" : "星雲_便り_試聴版.m4a" }

    @MainActor func playback(model: AppModel) -> PlaybackController {
        let url = model.localRoot.appending(path: name)
        let thumbnail = self == .filename ? DebugMediaFixtures.albumArt(title: "Night-Train", hue: 0.68) : nil
        return PlaybackController(model: model, telegramNetwork: .metered, telegramCoverFetch: { _, _, _, _, _ in thumbnail },
                                  telegramOpen: { _, _, _, expected in
            StreamSession(id: "telegram-stream-" + UUID().uuidString, url: url, size: nil, seekable: true, openedAudio: expected)
        })
    }

    @MainActor func open(model: AppModel, viewer: ViewerCenter) async throws {
        let id = UUID()
        model.connections = [Connection(id: id, name: "Telegram", service: .telegram, address: "", port: nil, user: "42",
                                        share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let location = LocationRef.connection(id)
        guard let session = model.telegramBrowseSession(location) else { throw CancellationError() }
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 9))
        let directory = try TelegramRoute.folder(folder).component()
        let route = TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 1, attachment: "document:11"))
        let binding = TelegramMusicBinding(session: session, directory: directory, handle: try route.component(),
                                           revision: "sample", token: UUID(), isCurrent: { true })
        let audio = EngineAudioMetadata(title: self == .tagged ? name : nil, artist: nil, duration: 45,
                                        artworkKey: self == .filename ? binding.artworkKey : nil,
                                        revisionKey: binding.revision, binding: binding)
        let url = model.localRoot.appending(path: name)
        try await write(to: url)
        try Task.checkCancellation()
        let item = EngineItem(name: name, path: try route.appending(to: directory), isDir: false, size: 0, hasSize: false, audio: audio)
        viewer.open(item, location: location, directory: directory, siblings: [item])
    }

    func write(to url: URL) async throws {
        let lyrics = AVMutableMetadataItem()
        lyrics.identifier = .iTunesMetadataLyrics
        lyrics.value = """
        [00:00.00]作曲：月灯工房
        [00:04.00]青い星を数えて
        [00:10.00]小さな切手を貼る
        [00:16.00]雲の向こうの町まで
        [00:23.00]手紙はそっと届く
        [00:31.00]明け方の窓辺に
        [00:38.00]青い星がひとつ
        """ as NSString
        var tags: [AVMetadataItem] = [lyrics]
        if self == .tagged {
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = "星雲の便り" as NSString
            let artist = AVMutableMetadataItem()
            artist.identifier = .commonIdentifierArtist
            artist.value = "藍色カルテット" as NSString
            let cover = AVMutableMetadataItem()
            cover.identifier = .iTunesMetadataCoverArt
            cover.dataType = kCMMetadataBaseDataType_JPEG as String
            cover.value = DebugMediaFixtures.albumArt(title: "星雲の便り", hue: 0.58) as NSData
            tags += [title, artist, cover]
        }
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 45, frequency: 262, tags: tags)
    }
}
#endif
#endif
