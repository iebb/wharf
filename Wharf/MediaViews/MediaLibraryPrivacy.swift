import SwiftUI
import UIKit

/// Cover this scene's window synchronously *before* the app switcher takes
/// its snapshot. A SwiftUI overlay under the player or a sheet isn't enough.
struct MediaLibraryPrivacy: UIViewRepresentable {
    let libraryVisible: Bool
    @EnvironmentObject private var viewer: ViewerCenter

    func makeUIView(context: Context) -> Observer { Observer() }

    func updateUIView(_ view: Observer, context: Context) {
        view.libraryVisible = libraryVisible
        view.playback = viewer.playback
    }

    static func dismantleUIView(_ view: Observer, coordinator: ()) { view.stop() }

    final class Observer: UIView {
        var libraryVisible = false
        weak var playback: PlaybackController?
        private weak var host: UIWindow?
        private let cover = UIView()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // UIKit can temporarily detach the presenting view under a full-
            // screen video. Retain the weak window association until teardown.
            guard let window, let scene = window.windowScene, window !== host else { return }
            stop()
            host = window
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(hideMedia(_:)), name: UIScene.willDeactivateNotification, object: scene)
            center.addObserver(self, selector: #selector(hideMedia(_:)), name: UIScene.didEnterBackgroundNotification, object: scene)
            center.addObserver(self, selector: #selector(restore(_:)), name: UIScene.didActivateNotification, object: scene)
        }

        func stop() {
            cover.removeFromSuperview()
            host = nil
            let center = NotificationCenter.default
            center.removeObserver(self, name: UIScene.willDeactivateNotification, object: nil)
            center.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: nil)
            center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
        }

        @objc private func hideMedia(_ notification: Notification) {
            guard let window = host, libraryVisible || playback?.isActive == true else { return }
            cover.backgroundColor = .systemBackground
            cover.frame = window.bounds
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.isUserInteractionEnabled = false
            cover.accessibilityElementsHidden = true
            window.addSubview(cover)
        }

        @objc private func restore(_ notification: Notification) { cover.removeFromSuperview() }
    }
}
