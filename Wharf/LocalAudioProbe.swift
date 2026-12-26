import AVFoundation
import Foundation

/// A visible Files row needs to distinguish a real song from a renamed video
/// or a broken file. No player, stream, cover lookup, playback or history entry.
enum LocalAudioProbe {
    static func durationIfPlayable(at url: URL) async -> Double? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        guard (try? await asset.load(.hasProtectedContent)) == false,
              (try? await asset.load(.isPlayable)) == true, !Task.isCancelled,
              (try? await asset.loadTracks(withMediaCharacteristic: .visual))?.isEmpty == true,
              (try? await asset.loadTracks(withMediaType: .audio))?.isEmpty == false,
              let duration = try? await asset.load(.duration), !Task.isCancelled else { return nil }
        let seconds = duration.seconds
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }
}
