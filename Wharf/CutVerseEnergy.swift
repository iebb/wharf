import AVFoundation
import MediaToolbox

/// Read-only analysis of the current item. No new URL, reader, second decoder or
/// audio session. AVPlayer and the tap share the same decoded sample buffers.
@MainActor
final class CutVerseEnergy {
    struct Window {
        let firstTick: Int64
        let levels: Data
        var payload: [String: Any] { ["first": firstTick, "levels": levels.base64EncodedString()] }
    }

    private weak var item: AVPlayerItem?
    private let tap: MTAudioProcessingTap
    private var bytes = [UInt8](repeating: 0, count: 3 * 1300)

    // Use only track metadata from the asset already open for playback.
    static func audioTrack(in asset: AVURLAsset) async -> AVAssetTrack? {
        guard !asset.url.isFileURL, !Task.isCancelled,
              (try? await asset.load(.hasProtectedContent)) == false, !Task.isCancelled else { return nil }
        return try? await asset.loadTracks(withMediaType: .audio).first
    }

    // Install once before playback. Replacing the mix on a playing item
    // would force AVPlayer to re-preroll when opening or closing CutVerse.
    init?(item: AVPlayerItem, track: AVAssetTrack) {
        guard item.audioMix == nil, track.asset === item.asset, let tap = WharfEnergyTapCreate() else { return nil }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        self.item = item
        self.tap = tap
        item.audioMix = mix
    }

    private var installed: Bool {
        guard let inputs = item?.audioMix?.inputParameters, inputs.count == 1 else { return false }
        return inputs.first?.audioTapProcessor === tap
    }

    private(set) var active = false

    func setActive(_ value: Bool) {
        active = value && installed
        WharfEnergySetActive(tap, active)
    }

    func window(at time: Double) -> Window? {
        guard active, installed, time.isFinite, (0..<1e9).contains(time) else { return nil }
        let tick = Int64(time * 100)
        var first: Int64 = 0
        let capacity = Int32(bytes.count / 3)
        let count = Int(WharfEnergyCopy(tap, tick, &first, &bytes, capacity))
        guard count > 0, first + Int64(count) > tick - 15 else { return nil }
        return Window(firstTick: first, levels: Data(bytes.prefix(count * 3)))
    }
}
