import AVKit
import SwiftUI
import UIKit

/// One PiP transition, owned by one loaded item (not just a filename or queue slot).
struct VideoPictureInPicture: Equatable {
    enum Phase { case inline, starting, floating, restoring, restored }
    enum Stop { case ignore, keepPlayback, closePlayback }

    private(set) var phase: Phase = .inline
    var isContinuing: Bool { phase != .inline }

    mutating func willStart() {
        if phase == .inline { phase = .starting }
    }

    mutating func didStart() -> Bool {
        guard phase == .starting else { return false }
        phase = .floating
        return true
    }

    mutating func failedToStart() {
        if phase == .starting { phase = .inline }
    }

    mutating func beginRestore() -> Bool {
        guard phase == .floating || phase == .starting else { return false }
        phase = .restoring
        return true
    }

    mutating func didRestore() {
        if phase == .restoring { phase = .restored }
    }

    mutating func didStop(ownsVideoSurface: Bool) -> Stop {
        let ended = phase
        phase = .inline
        switch ended {
        case .inline: return .ignore
        case .restored: return ownsVideoSurface ? .keepPlayback : .closePlayback
        case .starting, .floating, .restoring: return .closePlayback
        }
    }
}

/// Holds the original AVKit controller while SwiftUI removes its viewer to
/// reveal the browser. Restoring re-embeds that controller; nothing reopens the
/// stream, replaces the shared AVPlayerItem, seeks, or issues Play.
@MainActor
final class VideoPlaybackPresentation: NSObject {
    let itemID: UUID
    let controller = AVPlayerViewController()
    private weak var playback: PlaybackController?
    weak var viewer: ViewerCenter?
    private(set) var pictureInPicture = VideoPictureInPicture()
    private weak var sourceWindow: UIWindow?
    private weak var host: VideoPlayerHost?
    private var restoreCompletion: (@Sendable (Bool) -> Void)?
    private var restoreTimeout: Task<Void, Never>?

    init(playback: PlaybackController, itemID: UUID, supportsPiP: Bool) {
        self.playback = playback
        self.itemID = itemID
        super.init()
        controller.delegate = self
        controller.player = playback.player
        // PlaybackController publishes Now Playing for the whole queue.
        controller.updatesNowPlayingInfoCenter = false
        controller.allowsPictureInPicturePlayback = supportsPiP
        // The embedded player uses the native button. If the user goes native
        // full screen, AVKit can apply the system Start PiP Automatically setting.
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = UIColor(red: 8 / 255, green: 11 / 255, blue: 16 / 255, alpha: 1)
    }

    private var ownsCurrentItem: Bool {
        playback?.ownsVideoPresentation(self) == true
    }

    /// Starting PiP hasn't handed off the viewer yet, and a restore can
    /// already own the surface before AVKit finishes stopping PiP.
    var shouldCloseOnPlaybackFailure: Bool {
        guard pictureInPicture.isContinuing else { return false }
        return pictureInPicture.phase == .floating || !ownsCurrentItem ||
            viewer?.playback !== playback || viewer?.surface != .video
    }

    func attach(to host: VideoPlayerHost) {
        guard ownsCurrentItem else { return }
        self.host = host
        if controller.parent !== host {
            if let previous = controller.parent as? VideoPlayerHost { detach(from: previous) }
            self.host = host
            host.addChild(controller)
            controller.view.frame = host.view.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.addSubview(controller.view)
            controller.didMove(toParent: host)
        }
        hostDidAppear(host)
    }

    func detach(from host: VideoPlayerHost) {
        if self.host === host { self.host = nil }
        guard controller.parent === host else { return }
        controller.willMove(toParent: nil)
        controller.view.removeFromSuperview()
        controller.removeFromParent()
    }

    func hostDidAppear(_ host: VideoPlayerHost) {
        guard ownsCurrentItem, self.host === host, host.isVisible,
              viewer?.surface == .video, let window = host.view.window else { return }
        if pictureInPicture.phase == .restoring {
            guard sourceWindow === window, restoreCompletion != nil,
                  !sequence(first: host as UIViewController, next: { $0.parent }).contains(where: { $0.isBeingDismissed })
            else { return }
            pictureInPicture.didRestore()
            finishRestore(true)
        }
    }

    func invalidate() {
        finishRestore(false)
        controller.delegate = nil
        controller.allowsPictureInPicturePlayback = false
        controller.player = nil
    }
}

// AVKit delivers these UIKit presentation callbacks on the main thread, but
// its Objective-C delegate protocol does not express that isolation. Keep the
// synchronous callback ordering and use Swift's runtime actor check here.
extension VideoPlaybackPresentation: @preconcurrency AVPlayerViewControllerDelegate {
    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        guard ownsCurrentItem, viewer?.surface == .video,
              let window = host?.view.window ?? playerViewController.view.window else { return }
        sourceWindow = window
        pictureInPicture.willStart()
        playback?.updateVideoBackgroundPolicy()
    }

    func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        guard ownsCurrentItem, pictureInPicture.didStart() else { return }
        // Only give up the surface we own. A new editor, gallery, or queued
        // replacement must not be dismissed by a delayed AVKit callback.
        viewer?.handOffVideoToPictureInPicture(self)
    }

    func playerViewController(_ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
        guard ownsCurrentItem else { return }
        pictureInPicture.failedToStart()
        playback?.updateVideoBackgroundPolicy()
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        guard ownsCurrentItem, let viewer, mayRestore(in: viewer), pictureInPicture.beginRestore() else {
            completionHandler(false)
            return
        }
        restoreCompletion = completionHandler
        restoreTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.finishRestore(false)
        }
        // As in Apple’s standard player example, complete only once the same
        // controller is visible, and avoid a second presentation animation.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { viewer.surface = .video }
        if let host { hostDidAppear(host) }
    }

    private func mayRestore(in viewer: ViewerCenter) -> Bool {
        guard let window = sourceWindow, let root = window.rootViewController,
              !window.isHidden, viewer.canRestorePictureInPicture else { return false }
        guard let presented = root.presentedViewController, !presented.isBeingDismissed else { return true }
        // Allow the original video cover if a quick restore arrives before its
        // dismissal. Don't present over a browser sheet or alert.
        guard presented.presentedViewController == nil, let host else { return false }
        return host.view.isDescendant(of: presented.view)
    }

    private func finishRestore(_ restored: Bool) {
        restoreTimeout?.cancel()
        restoreTimeout = nil
        let completion = restoreCompletion
        restoreCompletion = nil
        completion?(restored)
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        guard ownsCurrentItem else { return }
        switch pictureInPicture.didStop(ownsVideoSurface: viewer?.surface == .video) {
        case .ignore: break
        case .keepPlayback: playback?.updateVideoBackgroundPolicy()
        case .closePlayback:
            finishRestore(false)
            if ownsCurrentItem { playback?.close() }
        }
    }
}

@MainActor
final class VideoPlayerHost: UIViewController {
    weak var presentation: VideoPlaybackPresentation?
    private(set) var isVisible = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        presentation?.hostDidAppear(self)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
    }
}
