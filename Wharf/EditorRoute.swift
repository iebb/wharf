import SwiftUI

/// A text or code file to open in the editor.
struct EditorFile: Identifiable, Hashable {
    var id: EditorDocumentID
}

/// Routes text and code files to the editor. Kept apart from other viewers so
/// each route can be added to FolderView with one call.
enum EditorRoute {
    static func file(for item: EngineItem, location: LocationRef, directory: String) -> EditorFile? {
        guard !item.isDir, EditorLanguage.detect(fileName: item.name) != nil else { return nil }
        return EditorFile(id: EditorDocumentID(location: location, path: directory.isEmpty ? item.name : directory + "/" + item.name))
    }
}

extension View {
    /// Presents the editor full screen; `onDismiss` lets the folder refresh.
    func editorCover(_ file: Binding<EditorFile?>, onDismiss: @escaping () -> Void) -> some View {
        modifier(EditorCover(file: file, onDismiss: onDismiss))
    }
}

private struct EditorCover: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @Binding var file: EditorFile?
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content.fullScreenCover(item: $file, onDismiss: onDismiss) { file in
            EditorView(file: file).environmentObject(model)
        }
    }
}
