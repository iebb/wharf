import SwiftUI

/// Current-track status in the queue, folders and playlists, not a transport action.
enum PlaybackIndicator {
    static func symbol(playing: Bool) -> String { playing ? "waveform" : "pause.fill" }
}

/// In short windows the controls travel with the queue. Otherwise the caller
/// keeps them pinned above this same list and supplies an EmptyView.
struct PlayerQueue<Header: View>: View {
    @EnvironmentObject private var playback: PlaybackController
    @ViewBuilder var header: Header
    @State private var editingItem: UUID?
    @State private var order = PlayerQueueOrder()
    @State private var cleared = false

    var body: some View {
        let snapshot = PlayerQueueSnapshot(files: playback.queue, current: playback.index, item: playback.itemID)
        let rows = order.rows(for: snapshot)
        let editing = editingItem == snapshot.item && !rows.isEmpty
        List {
            VStack(spacing: 12) {
                header
                HStack(spacing: 12) {
                    // This list contains only future occurrences; the playing
                    // state belongs to the player above, not the first row.
                    Text("Next")
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if !rows.isEmpty {
                        Button {
                            editingItem = editing ? nil : snapshot.item
                        } label: {
                            Text(editing ? LocalizedStringKey("Done") : "Edit")
                                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                                .contentShape(Rectangle())
                        }
                        .foregroundStyle(WharfColor.accent)
                        .layoutPriority(1)
                        .accessibilityLabel(editing ? "Done Editing" : "Edit Up Next")
                    }
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(.borderless)
            .environment(\.editMode, .constant(.inactive))
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if rows.isEmpty {
                Text("Nothing else is queued.")
                    .foregroundStyle(WharfColor.mutedForeground)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            ForEach(rows) { row in
                PlayerQueueRow(file: row.file, position: row.offset + 1, count: rows.count,
                               editing: editing, cleared: cleared) {
                    guard editingItem == nil, snapshot.accepts(IndexSet(integer: row.offset), in: playback) else { return }
                    // jump(to: FileRef) would select the first copy, possibly even a past track.
                    playback.jumpUpNext(at: row.offset)
                } remove: {
                    let offsets = IndexSet(integer: row.offset)
                    guard snapshot.accepts(offsets, in: playback) else { return }
                    playback.removeUpNext(at: offsets)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + 52 }
                .moveDisabled(!editing || rows.count < 2)
            }
            .onMove { source, destination in
                guard editingItem == snapshot.item,
                      snapshot.accepts(source, destination: destination, in: playback) else { return }
                playback.moveUpNext(from: source, to: destination)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, .constant(editing ? .active : .inactive))
        .onChange(of: snapshot.item) { editingItem = nil }
        .onChange(of: rows.isEmpty) { if rows.isEmpty { editingItem = nil } }
        // Settings posts before removing the on-disk cache asynchronously.
        // Retire even offscreen rows; don't immediately reread the old files.
        .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramImagesCleared)) { _ in cleared = true }
    }
}

/// List offsets describe the future slice at the start of the interaction,
/// not the queue after a skip, auto-advance, retry, insertion or another edit.
struct PlayerQueueSnapshot: Equatable {
    let files: [FileRef]
    let current: Int?
    let item: UUID

    func accepts(_ source: IndexSet, destination: Int? = nil, live: Self) -> Bool {
        guard self == live, let current, files.indices.contains(current),
              let first = source.first, first >= 0, let last = source.last else { return false }
        let count = files.count - current - 1
        return last < count && (destination.map { (0...count).contains($0) } ?? true)
    }

    @MainActor func accepts(_ source: IndexSet, destination: Int? = nil, in playback: PlaybackController) -> Bool {
        accepts(source, destination: destination,
                live: Self(files: playback.queue, current: playback.index, item: playback.itemID))
    }
}

/// Avoid rebuilding the occurrence map on every progress tick. Different
/// FileRefs for one recording keep their own IDs; even reinserting the exact
/// same FileRef cannot give List two rows with the same identity.
final class PlayerQueueOrder {
    struct Row: Identifiable {
        struct ID: Hashable {
            let file: UUID
            let occurrence: Int
        }
        let id: ID
        let file: FileRef
        let offset: Int
    }

    private var previous: PlayerQueueSnapshot?
    private var entries: [Row] = []

    func rows(for snapshot: PlayerQueueSnapshot) -> [Row] {
        if previous == snapshot { return entries }
        previous = snapshot
        entries = []
        guard let current = snapshot.current, snapshot.files.indices.contains(current) else { return [] }
        var occurrences: [UUID: Int] = [:]
        for (index, file) in snapshot.files.enumerated() {
            let ordinal = occurrences[file.id, default: 0]
            occurrences[file.id] = ordinal + 1
            if index > current {
                entries.append(Row(id: .init(file: file.id, occurrence: ordinal), file: file, offset: index - current - 1))
            }
        }
        return entries
    }
}

/// Display only: never attach saved words to FileRef as listing metadata.
struct PlaylistQueueLabel: Equatable {
    let title: String
    let artist: String?
    let duration: Double?

    static var unavailable: Self { Self(title: String(localized: "Unavailable"), artist: nil, duration: nil) }
}

private struct PlayerQueueRow: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dynamicTypeSize) private var typeSize
    let file: FileRef
    let position: Int
    let count: Int
    let editing: Bool
    let cleared: Bool
    let jump: () -> Void
    let remove: () -> Void
    @State private var originalSource: PlayerQueueLookup.Source?
    @State private var loaded: PlayerQueueLookup.Result?

    var body: some View {
        let saved = playback.playlistQueueLabel(for: file)
        let current = saved == nil ? PlayerQueueLookup(file: file, model: model) : nil
        // A reconnect doesn't reauthorize the old queue entry. Telegram's
        // listing tags stay available across a thumbnail clear, never its art.
        let lookup = originalSource == nil || originalSource == current?.source ? current : nil
        let disk = cleared || lookup?.source.session != nil ? nil : lookup
        let match = lookup?.telegramPeek(in: model, includeImage: !cleared, playback: playback) ?? (loaded?.lookup == disk ? loaded : nil)
        let title = saved?.title ?? MusicTitle.display(metadata: match?.title, filename: file.name)
        let tag = (saved?.artist ?? match?.artist)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = tag?.isEmpty == false ? tag : nil
        let seconds = saved?.duration ?? match?.duration
        let spoken = [title, artist, MediaText.spokenDuration(seconds)].compactMap { $0 }.joined(separator: ", ")
        let label = Text(verbatim: spoken)
        let track = HStack(alignment: typeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            if ViewerRouter.route(for: file.name) == .video {
                WharfArtworkPlaceholder(systemImage: "film", side: 40, radius: 8)
            } else {
                MusicSleeve(image: match?.image, side: 40, radius: 8)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                if let artist {
                    Text(verbatim: artist).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                }
            }
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let duration = MediaText.duration(seconds), !typeSize.isAccessibilitySize, !editing {
                Text(verbatim: duration).font(.footnote.monospacedDigit()).foregroundStyle(WharfColor.mutedForeground)
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 60)
        .contentShape(Rectangle())

        HStack(spacing: 4) {
            if editing {
                Button(role: .destructive, action: remove) {
                    Image(systemName: "minus.circle.fill").font(.title2)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(title) from Up Next")
                .accessibilityHint("Keeps the file in its folder.")
                track.accessibilityElement(children: .ignore)
                    .accessibilityLabel(label)
                    .accessibilityValue("\(position) of \(count)")
            } else {
                Button(action: jump) { track }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label)
                    .accessibilityValue("\(position) of \(count)")
                    .accessibilityHint("Plays this track now.")
            }
        }
        .swipeActions {
            if !editing {
                Button("Remove", systemImage: "minus.circle", role: .destructive, action: remove)
                    .accessibilityLabel("Remove \(title) from Up Next")
                    .accessibilityHint("Keeps the file in its folder.")
            }
        }
        .onAppear { if originalSource == nil { originalSource = current?.source } }
        .task(id: disk) {
            guard !Task.isCancelled else { return }
            guard let disk else { loaded = nil; return }
            let result = await disk.diskPeek(in: model)
            guard !Task.isCancelled else { return }
            loaded = result
        }
    }
}

/// Non-playlist rows can consult a current listing's memory image or a
/// versioned Music record. Neither route is a request to open the song.
struct PlayerQueueLookup: Equatable {
    struct Source: Equatable {
        let session: TelegramBrowseSession?
        let placeRevision: UUID?
    }

    let file: FileRef
    let source: Source
    let imageGeneration: UUID

    struct Result {
        let lookup: PlayerQueueLookup
        let title: String?
        let artist: String?
        let duration: Double?
        let image: UIImage?
    }

    @MainActor init?(file: FileRef, model: AppModel) {
        guard ViewerRouter.route(for: file.name) == .audio, !model.isEmail(file.location),
              model.allowsFolderRoute(file.location), model.acceptsMusicScope(file.musicScope, at: file.location) else { return nil }
        if case .folder(let id) = file.location, !model.pickedFolders.contains(where: { $0.id == id }) { return nil }
        let session = model.telegramBrowseSession(file.location)
        if model.isTelegram(file.location) {
            guard file.telegramSource != nil, session != nil else { return nil }
        } else {
            // A filename and size alone do not prove that the contents match.
            guard file.telegramSource == nil, file.audio == nil, file.modTime?.isEmpty == false else { return nil }
        }
        self.file = file
        source = Source(session: session, placeRevision: model.placeRevisions[file.location])
        imageGeneration = model.telegramCache.imageGeneration
    }

    @MainActor func telegramPeek(in model: AppModel, includeImage: Bool, playback: PlaybackController? = nil) -> Result? {
        guard let session = source.session, session == model.telegramBrowseSession(file.location),
              source.placeRevision == model.placeRevisions[file.location],
              imageGeneration == model.telegramCache.imageGeneration, let audio = file.audio,
              audio.matches(session: session, directory: file.directory, handle: file.openPath) else { return nil }
        let active = playback?.musicPresentation(for: file)
        let cached = includeImage && audio.artworkKey == audio.binding?.artworkKey
            ? model.cachedTelegramMusicCover(location: file.location, path: file.openPath, artworkKey: audio.artworkKey) : nil
        let tags = active.map { EngineAudioMetadata(title: $0.title, artist: $0.artist, duration: $0.duration, artworkKey: nil) }
        let song = TelegramTrackPresentation(filename: file.name, listing: audio, active: tags)
        return Result(lookup: self, title: song.title, artist: song.artist, duration: song.duration,
                      image: includeImage ? active?.artwork ?? cached : nil)
    }

    @MainActor func diskPeek(in model: AppModel, cache: MediaDetailsCache? = nil) async -> Result? {
        guard source.session == nil, !Task.isCancelled, self == Self(file: file, model: model) else { return nil }
        let result = await readRecord(cache: cache)
        guard !Task.isCancelled, self == Self(file: file, model: model) else { return nil }
        return result
    }

    @concurrent private func readRecord(cache: MediaDetailsCache?) async -> Result? {
        guard !Task.isCancelled, file.musicScope?.isCurrent != false,
              let record = (cache ?? .shared).record(for: file.musicCacheKey, touch: false),
              !Task.isCancelled else { return nil }
        let image = MusicArtwork.thumbnail(record.thumbnail, pixels: 120).flatMap { UIImage(data: $0)?.preparingForDisplay() }
        return Result(lookup: self, title: record.details.title, artist: record.details.artist, duration: record.details.duration, image: image)
    }
}
