import Accelerate
import AVFoundation
import Foundation

/// HyperSync v4 input [2, L]. Load on a worker task, never on an audio callback.
nonisolated struct HyperSyncAudio: Sendable {
    enum Failure: Error {
        case nonLocalURL, unsupportedFormat, tooLong, invalidAudio, silent
        case open(domain: String, code: Int)
        case read(offset: Int, requested: Int, domain: String, code: Int)
        case truncated(expected: Int, decoded: Int)
    }

    static let sampleRate = 24_000
    static let sampleLimit = Int(HS_MAX_SECONDS) * sampleRate
    static func accepts(duration: Double) -> Bool {
        duration.isFinite && (1...Double(HS_MAX_SECONDS)).contains(duration)
    }
    let left: [Float]
    let right: [Float]
    var sampleCount: Int { left.count }
    var frameCount10ms: Int { sampleCount / 240 + 1 }
    var durationSeconds: Double { Double(sampleCount) / Double(Self.sampleRate) }

    static func load(_ url: URL, maxSamples: Int = sampleLimit) throws -> Self {
        try Task.checkCancellation()
        guard url.isFileURL, (url.host ?? "").isEmpty else { throw Failure.nonLocalURL }
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            let cause = error as NSError
            throw Failure.open(domain: cause.domain, code: cause.code)
        }
        defer { if #available(macOS 15, iOS 18, *) { file.close() } }
        let format = file.processingFormat
        guard let rate = Int(exactly: format.sampleRate), (8_000...384_000).contains(rate),
              (1...32).contains(format.channelCount) else { throw Failure.unsupportedFormat }
        let limit = min(maxSamples, sampleLimit)
        guard limit > 0 else { throw Failure.tooLong }
        let sourceLimit = limit * rate / sampleRate
        let declared = file.length
        guard declared > 0 else { throw Failure.invalidAudio }
        guard declared <= AVAudioFramePosition(sourceLimit) else { throw Failure.tooLong }
        let expected = Int(declared)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            throw Failure.invalidAudio
        }

        let filter = try Resampler(rate: rate)
        let stereo = format.channelCount >= 2
        var left = [Float](), right = [Float]()
        let capacity = filter.length(expected)
        left.reserveCapacity(capacity)
        if stereo { right.reserveCapacity(capacity) }
        var leftWindow = [Float](repeating: 0, count: 2 * filter.radius)
        var rightWindow = leftWindow
        var consumed = 0
        // Some file readers throw eofErr instead of returning an empty buffer. Read only
        // the remaining frames and flush the sinc tail with the last block, not another read.
        while consumed < expected {
            try Task.checkCancellation()
            let requested = min(Int(buffer.frameCapacity), expected - consumed)
            do {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(requested))
            } catch {
                let cause = error as NSError
                throw Failure.read(offset: consumed, requested: requested, domain: cause.domain, code: cause.code)
            }
            let n = Int(buffer.frameLength)
            guard n > 0 else { throw Failure.truncated(expected: expected, decoded: consumed) }
            guard n <= requested, let channels = buffer.floatChannelData else { throw Failure.invalidAudio }
            let finalBlock = consumed + n == expected
            filter.append(channels[0], count: n, offset: consumed, finalBlock: finalBlock,
                          window: &leftWindow, to: &left)
            if stereo {
                filter.append(channels[1], count: n, offset: consumed, finalBlock: finalBlock,
                              window: &rightWindow, to: &right)
            }
            consumed += n
        }
        guard left.count == capacity, !stereo || right.count == capacity else { throw Failure.invalidAudio }
        let leftEnergy = try energy(left)
        let rightEnergy = stereo ? try energy(right) : leftEnergy
        let meanSquare = (leftEnergy + rightEnergy) / Double(2 * left.count)
        guard meanSquare.isFinite else { throw Failure.invalidAudio }
        guard meanSquare > 0 else { throw Failure.silent }
        // api.py applies one gain across both channels, including its stabilizing epsilon.
        let gain = Float(0.1 / sqrt(meanSquare + 1e-8))
        scale(&left, by: gain)
        if stereo { scale(&right, by: gain) }
        try Task.checkCancellation()
        return Self(left: left, right: stereo ? right : left)
    }

    private static func energy(_ samples: [Float]) throws -> Double {
        try samples.withUnsafeBufferPointer { data in
            var sum = 0.0
            for i in stride(from: 0, to: data.count, by: 8_192) {
                try Task.checkCancellation()
                var block: Float = 0
                vDSP_svesq(data.baseAddress! + i, 1, &block, vDSP_Length(min(8_192, data.count - i)))
                sum += Double(block)
            }
            return sum
        }
    }

    private static func scale(_ samples: inout [Float], by factor: Float) {
        var gain = factor
        samples.withUnsafeMutableBufferPointer { data in
            vDSP_vsmul(data.baseAddress!, 1, &gain, data.baseAddress!, 1, vDSP_Length(data.count))
        }
    }

    /// Polyphase form of torchaudio.functional.resample's default Hann-windowed sinc.
    /// Absolute phase and zero extension avoid converter priming and per-block rounding.
    private struct Resampler {
        let up: Int, down: Int, radius: Int
        let coefficients: [Float]

        init(rate: Int) throws {
            var a = rate, b = HyperSyncAudio.sampleRate
            while b != 0 { (a, b) = (b, a % b) }
            up = HyperSyncAudio.sampleRate / a
            down = rate / a
            let cutoff = 0.99 * min(1, Double(up) / Double(down))
            radius = up == down ? 0 : Int(ceil(6 / cutoff))
            var table = [Float]()
            table.reserveCapacity(up * (2 * radius + 1))
            for phase in 0..<up {
                if phase % 128 == 0 { try Task.checkCancellation() }
                for tap in -radius...radius {
                    let x = (Double(tap) - Double(phase) / Double(up)) * cutoff
                    let angle = Double.pi * x
                    let window = cos(angle / 12)
                    let sinc = x == 0 ? 1 : sin(angle) / angle
                    table.append(abs(x) < 6 ? Float(cutoff * sinc * window * window) : 0)
                }
            }
            coefficients = table
        }

        func length(_ frames: Int) -> Int { (frames * up + down - 1) / down }

        func append(_ source: UnsafePointer<Float>, count: Int, offset: Int, finalBlock: Bool,
                    window: inout [Float], to output: inout [Float]) {
            let block = UnsafeBufferPointer(start: source, count: count)
            guard radius > 0 else { output.append(contentsOf: block); return }
            // Keep two radii: one of history and one waiting for future samples.
            window.append(contentsOf: block)
            if finalBlock { window.append(contentsOf: repeatElement(0, count: radius)) }
            let end = length(max(0, offset + count - (finalBlock ? 0 : radius)))
            let taps = radius * 2 + 1
            window.withUnsafeBufferPointer { input in
                coefficients.withUnsafeBufferPointer { kernels in
                    for k in output.count..<end {
                        let position = k * down
                        let start = position / up + radius - offset
                        let phase = position % up
                        var value: Float = 0
                        vDSP_dotpr(input.baseAddress! + start, 1, kernels.baseAddress! + phase * taps,
                                   1, &value, vDSP_Length(taps))
                        output.append(value)
                    }
                }
            }
            window.removeFirst(count)
        }
    }
}
