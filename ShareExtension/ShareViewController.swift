import SwiftUI
import UIKit

/// Save to Wharf: the share sheet's "Wharf". Copies what was shared into its
/// own temporary folder, then saves with the engine in-process; Telegram
/// sends are handed to the app (design rev. 2 §7).
final class ShareViewController: UIViewController {
    private var model: ShareSheetModel?

    override func viewDidLoad() {
        super.viewDidLoad()
        let deviceName = UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "On My iPad") : String(localized: "On My iPhone")
        let model = ShareSheetModel(backend: EngineShareBackend(deviceName: deviceName)) { [weak self] completed in
            self?.finish(completed)
        }
        self.model = model
        let host = UIHostingController(rootView: ShareSheetView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)

        // Handed to the loader once and not touched here again.
        nonisolated(unsafe) let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task {
            let items = await ShareItemLoader.load(providers)
            model.setItems(items)
        }
    }

    private func finish(_ completed: Bool) {
        if completed {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
        }
    }
}
