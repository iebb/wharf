#if DEBUG
import AVFoundation
import UIKit

/// Synthetic media for simulator checks (WHARF_UI_FIXTURES=1 only). Nothing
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

    private static func writeVideo(to url: URL) async throws {
        let width = 640, height = 360, fps: Int32 = 30, frames = 12 * Int(fps)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let horizon = height * 3 / 5
            let sun = (frame * 2) % width
            for y in 0..<height {
                for x in 0..<width {
                    let p = base + y * stride + x * 4
                    let inSun = (x - sun) * (x - sun) + (y - 90) * (y - 90) < 900
                    if inSun { p[0] = 120; p[1] = 220; p[2] = 255 }
                    else if y < horizon { p[0] = UInt8(200 - y / 3); p[1] = UInt8(140 + y / 4); p[2] = 60 }
                    else { p[0] = 150; p[1] = 90; p[2] = UInt8(20 + (x + frame * 3) % 40) }
                    p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    private static func writeAudio(to url: URL, title: String, frequency: Double) async throws {
        let raw = url.deletingPathExtension().appendingPathExtension("raw.m4a")
        try? FileManager.default.removeItem(at: raw)
        let rate = 44_100.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        do {
            let file = try AVAudioFile(forWriting: raw, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
            ])
            let chunk: AVAudioFrameCount = 44_100
            for second in 0..<90 {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk)!
                buffer.frameLength = chunk
                for channel in 0..<2 {
                    let samples = buffer.floatChannelData![channel]
                    for i in 0..<Int(chunk) {
                        let t = Double(second) + Double(i) / rate
                        let swell = 0.5 + 0.5 * sin(t * 0.7)
                        samples[i] = Float(0.15 * swell * sin(2 * .pi * frequency * t))
                    }
                }
                try file.write(from: buffer)
            }
        }
        let asset = AVURLAsset(url: raw)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { return }
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        let artistItem = AVMutableMetadataItem()
        artistItem.identifier = .commonIdentifierArtist
        artistItem.value = "Wharf Test Tones" as NSString
        export.metadata = [titleItem, artistItem]
        try await export.export(to: url, as: .m4a)
        try? FileManager.default.removeItem(at: raw)
    }
}
#endif
