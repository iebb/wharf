import SwiftUI

/// A text or code file to open in the editor.
struct EditorFile: Identifiable, Hashable {
    var id: EditorDocumentID
}

/// Open still routes by type. Only advertise Edit if the listing doesn't
/// already rule it out; the editor checks the actual bytes and permissions.
enum EditorRoute {
    static func file(for item: EngineItem, location: LocationRef, directory: String) -> EditorFile? {
        guard !item.isDir, !item.hasSize || item.size <= EditorLimits.editableBytes,
              ViewerRouter.route(for: item.name) == .editor else { return nil }
        let file = FileRef(item, location: location, directory: directory)
        return EditorFile(id: EditorDocumentID(location: location, path: file.path, handle: file.handle))
    }
}
