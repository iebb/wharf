import SwiftUI

/// A text or code file to open in the editor.
struct EditorFile: Identifiable, Hashable {
    var id: EditorDocumentID
}

/// The editor's Edit action. Whether a file is text is ViewerRouter's call,
/// so Edit and Open always agree.
enum EditorRoute {
    static func file(for item: EngineItem, location: LocationRef, directory: String) -> EditorFile? {
        guard !item.isDir, ViewerRouter.route(for: item.name) == .editor else { return nil }
        let file = FileRef(item, location: location, directory: directory)
        return EditorFile(id: EditorDocumentID(location: location, path: file.path, handle: file.handle))
    }
}
