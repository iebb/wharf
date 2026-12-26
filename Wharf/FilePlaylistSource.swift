import SwiftUI

extension LocalPlaylistTrack {
    /// In a Copy sheet the originally selected track can outlive a refresh,
    /// a file replacement, or the account that granted access to the message.
    @MainActor func canStartPlaylistDraft(in model: AppModel) -> Bool {
        isCurrent(in: model) && (isTelegram || localIssue(root: model.localRoot) == nil)
    }
}

@MainActor enum FilePlaylistSource {
    struct Selection {
        private let file: FileRef
        private let version: LocalTransferVersion

        @MainActor init?(_ file: FileRef, in model: AppModel) {
            guard file.audio == nil, file.musicScope == nil, HistoryFile.kind(file) == .music,
                  let version = HistoryFile.version(file, root: model.localRoot),
                  model.localPlaylists.canAdd(file, version: version) else { return nil }
            self.file = file
            self.version = version
        }

        @MainActor func verify(in model: AppModel) async -> LocalPlaylistTrack? {
            guard !Task.isCancelled, HistoryFile.version(file, root: model.localRoot) == version else { return nil }
            let url = model.localRoot.appendingPathComponent(file.path)
            guard let seconds = await LocalAudioProbe.durationIfPlayable(at: url), !Task.isCancelled else { return nil }
            // The store checks the complete stat identity after the await,
            // and once more before persisting. A filename is never a recording ID.
            return model.localPlaylists.track(for: file, version: version, duration: seconds)
        }
    }

    static func verified(_ file: FileRef, in model: AppModel) async -> LocalPlaylistTrack? {
        guard !Task.isCancelled else { return nil }
        return await Selection(file, in: model)?.verify(in: model)
    }
}

/// Keep proof on the individual materialized local row, not a cache keyed by
/// filename. A refresh or a reused cell immediately invalidates the old menu.
struct FilePlaylistMenu<Menu: View, Actions: View>: ViewModifier {
    let file: FileRef
    let listing: UUID?
    @ViewBuilder let menu: (LocalPlaylistTrack?) -> Menu
    @ViewBuilder let actions: (LocalPlaylistTrack?) -> Actions
    @EnvironmentObject private var model: AppModel

    private struct Key: Equatable {
        let listing: UUID?
        let path: [UInt8]
        let size: Int64?
        let stamp: String?
    }
    @State private var verified: (key: Key, track: LocalPlaylistTrack)?

    @ViewBuilder func body(content: Content) -> some View {
        if HistoryFile.kind(file) == .music {
            let key = Key(listing: listing, path: Array(file.path.utf8), size: file.size, stamp: file.modTime)
            let track = verified?.key == key ? verified?.track : nil
            content
                .contextMenu { menu(track) }
                .accessibilityActions { actions(track) }
                .task(id: key) {
                    verified = nil
                    if let draft = await FilePlaylistSource.verified(file, in: model), !Task.isCancelled {
                        verified = (key, draft)
                    }
                }
        } else {
            content.contextMenu { menu(nil) }
        }
    }
}
