import SwiftUI

/// Settings → Storage: the on-device thumbnails and track details.
struct MediaStorageSection: View {
    @EnvironmentObject private var model: AppModel
    var cache: MediaDetailsCache = .shared
    @State private var size: Int64?

    var body: some View {
        Section {
            LabeledContent("Thumbnails and Track Details") {
                if let size { Text(verbatim: FileText.bytes(size)) } else { Text(verbatim: "") }
            }
            Button("Clear Thumbnails") {
                model.telegramCache.clearImages()
                let cache = cache
                Task {
                    await Task.detached(priority: .userInitiated) { cache.clear() }.value
                    await measure()
                }
            }
            .disabled(size == 0 && model.telegramCache.photos.isEmpty && model.telegramCache.thumbnails.isEmpty)
        } header: {
            Text("Storage")
        } footer: {
            Text("Wharf keeps thumbnails, artwork and track details from your files on this device so it doesn't have to read them again. Clearing them doesn't change your files.")
        }
        .task { await measure() }
    }

    private func measure() async {
        let cache = cache
        size = await Task.detached(priority: .utility) { cache.totalBytes }.value
    }
}
