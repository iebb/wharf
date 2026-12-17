import SwiftUI
import UIKit

/// Only IDs cross a presentation boundary. A second tap on the same recording
/// is a different request, even if the previous dismissal or open is still finishing.
struct CachedMusicRequest: Identifiable, Equatable {
    let id = UUID()
    let track: UUID

    func resolve(in tracks: [CachedMusicTrack], current: Self?) -> CachedMusicTrack? {
        guard current == self else { return nil }
        return tracks.first { $0.id == track }
    }
}

/// Insert directly in Music's List. Don't start the viewer until this sheet has
/// actually dismissed: it owns a sheet on iPhone and replaces the stack on iPad.
struct CachedMusicSection: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.scenePhase) private var scenePhase
    private struct Session: Identifiable { let id = UUID() }
    @State private var session: Session?
    @State private var selection: CachedMusicRequest?
    @State private var opening: CachedMusicRequest?
    @State private var issue: Issue?
    @AccessibilityFocusState(for: .voiceOver) private var focused: Bool

    private enum Issue {
        case missing, unavailable, failed
        var title: LocalizedStringKey {
            switch self {
            case .missing: "No Longer Cached"
            case .unavailable: "Couldn’t Load Cached Music"
            case .failed: "Can’t Open This File"
            }
        }
    }

    var body: some View {
        if PlayedMusicPolicy.available {
            Section {
                Button { session = Session() } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "headphones").font(.title3).accessibilityHidden(true)
                        Text("Cached Music").font(.body.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if opening != nil || selection != nil {
                            ProgressView()
                        } else {
                            if !model.offlinePlayback.loadFailed && scenePhase == .active {
                                Text(model.cachedMusicEntries.count, format: .number)
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(WharfColor.mutedForeground).privacySensitive()
                            }
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary).accessibilityHidden(true)
                        }
                    }
                    .foregroundStyle(WharfColor.accent)
                    .padding(.vertical, 6)
                    .frame(minHeight: 55)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                .listRowSeparator(.visible, edges: .all)
                .disabled(opening != nil || selection != nil)
                .accessibilityIdentifier("cached-music")
                .accessibilityFocused($focused)
                .task(id: opening) { [opening] in
                    if let opening { await openSelection(opening) }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { selection = nil; opening = nil }
                }
                .sheet(item: $session, onDismiss: {
                    guard session == nil, scenePhase == .active else { return }
                    if let selection {
                        opening = selection
                        self.selection = nil
                    } else {
                        focused = true
                    }
                }) { presented in
                    NavigationStack {
                        CachedMusicList { id in
                            guard session?.id == presented.id, selection == nil, scenePhase == .active else { return }
                            selection = CachedMusicRequest(track: id)
                            session = nil
                        }
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") {
                                    if session?.id == presented.id { session = nil }
                                }
                            }
                        }
                    }
                    .tint(WharfColor.accent)
                }
                .alert(issue?.title ?? "", isPresented: presentsIssue, presenting: issue) { issue in
                    if issue == .unavailable {
                        Button("Try Again") { session = Session() }
                    }
                    Button("OK", role: .cancel) { focused = true }
                } message: { issue in
                    switch issue {
                    case .missing: Text("Open the track in its original folder to play it again.")
                    case .failed: Text("Check the original folder and try again.")
                    case .unavailable: EmptyView()
                    }
                }
            }
        }
    }

    private var presentsIssue: Binding<Bool> {
        Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })
    }

    private func openSelection(_ request: CachedMusicRequest) async {
        guard opening == request else { return }
        defer { if opening == request { opening = nil } }
        guard !Task.isCancelled, scenePhase == .active, viewer.surface == nil else { return }
        do {
            try await viewer.openCachedMusic(request.track)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError),
                  (error as? OfflinePlaybackStoreError) != .cancelled,
                  opening == request, scenePhase == .active, viewer.surface == nil else { return }
            model.reconcileCachedMusic()
            if model.offlinePlayback.loadFailed {
                issue = .unavailable
            } else if (error as? OfflinePlaybackStoreError) == .notCached || !model.cachedMusicEntries.contains(where: { $0.id == request.track }) {
                issue = .missing
            } else {
                issue = .failed
            }
        }
    }
}

/// Derived only from authorized, already indexed copies. The list and the
/// confirmation use the same display fields; none of them are a playback key.
struct CachedMusicTrack: Identifiable {
    let id: UUID
    let title: String
    let artist: String?
    let seconds: Double?
    let thumbnail: Data?
    private let insertedAt: Date
    private(set) var distinction: String?

    init(id: UUID, filename: String, insertedAt: Date, title: String?, artist: String?, duration: Double?, thumbnail: Data?) {
        self.id = id
        self.insertedAt = insertedAt
        self.title = MusicTitle.display(metadata: title?.trimmingCharacters(in: .whitespacesAndNewlines), filename: filename)
        let name = artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.artist = name?.isEmpty == false ? name : nil
        seconds = duration.flatMap { $0.isFinite && $0.rounded() > 0 && $0 < Double(Int64.max) ? $0.rounded() : nil }
        self.thumbnail = thumbnail
    }

    @MainActor var image: UIImage? { thumbnail.flatMap { UIImage(data: $0) } }
    var duration: String? { MediaText.duration(seconds) }
    var spokenDetail: String {
        [artist, MediaText.spokenDuration(seconds), distinction].compactMap { $0 }.joined(separator: ", ")
    }
    var spokenIdentity: String { [title, spokenDetail].filter { !$0.isEmpty }.joined(separator: ", ") }

    private struct Tags: Hashable {
        let title: String
        let artist: String?
        let seconds: Double?
    }

    private var tags: Tags {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        return Tags(title: title.folding(options: options, locale: .current),
                    artist: artist?.folding(options: options, locale: .current), seconds: seconds)
    }

    /// Use the displayed precision, not raw fractional durations. For copies
    /// cached in the very same second, break ties independently of LRU order.
    static func identified(_ tracks: [Self]) -> [Self] {
        var rows = tracks
        let groups = Dictionary(grouping: tracks.indices, by: { tracks[$0].tags })
        for group in groups.values {
            if group.count == 1, let index = group.first {
                if rows[index].distinction != nil { rows[index].distinction = nil }
                continue
            }
            let dates = Dictionary(grouping: group) { tracks[$0].insertedAt.formatted(date: .abbreviated, time: .standard) }
            for (date, copies) in dates {
                let ordered = copies.sorted { tracks[$0].id.uuidString < tracks[$1].id.uuidString }
                for (offset, index) in ordered.enumerated() {
                    rows[index].distinction = copies.count == 1
                        ? String(localized: "Cached \(date)")
                        : String(localized: "Cached \(date) · Copy \(offset + 1)")
                }
            }
        }
        return rows
    }

    static func rows(from entries: [OfflinePlaybackEntry]) -> [Self] {
        identified(entries.map { entry in
            let info = entry.musicInfo
            return CachedMusicTrack(id: entry.id, filename: entry.name, insertedAt: entry.insertedAt,
                                    title: info?.title, artist: info?.artist, duration: info?.duration,
                                    thumbnail: info?.thumbnail)
        })
    }
}

/// Settings manages copies without starting playback under the Settings sheet.
/// Only Music supplies a play action, scoped to one owner-approved snapshot ID.
struct CachedMusicList: View {
    var play: ((UUID) -> Void)? = nil
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var removing: CachedMusicRequest?
    @State private var showingStorage = false
    @State private var returnTo: (target: UUID, neighbor: UUID?)?
    @State private var controlsHeight: CGFloat = 88
    @AccessibilityFocusState(for: .voiceOver) private var focused: UUID?
    @AccessibilityFocusState(for: .voiceOver) private var emptyFocused: Bool

    var body: some View {
        let failed = model.offlinePlayback.loadFailed
        GeometryReader { bounds in
            VStack(spacing: 0) {
                if !failed {
                    songList(CachedMusicTrack.rows(from: model.cachedMusicEntries))
                    Divider()
                }
                // This view reconciles on appearance. Keep it outside the lazy
                // rows so scrolling never triggers another storage scan.
                ScrollView {
                    CachedMusicStorage(placement: .list)
                        .padding(.horizontal, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: failed ? bounds.size.height : min(controlsHeight, bounds.size.height / 2))
            }
        }
        .background { MediaLibraryPrivacy(libraryVisible: true) }
        .privacySensitive()
        .opacity(scenePhase == .active ? 1 : 0)
        .accessibilityHidden(scenePhase != .active)
        .navigationTitle("Cached Music")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if play != nil && model.offlinePlayback.limitBytes > 0 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingStorage = true } label: {
                        Label("Storage", systemImage: "gearshape").frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
        }
        .navigationDestination(isPresented: $showingStorage) {
            ScrollView {
                CachedMusicStorage(placement: .shortcut).wharfCard().padding(20)
            }
            .background(WharfColor.page)
            .navigationTitle("Storage")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { removing = nil; returnTo = nil }
        }
        .sheet(item: $removing, onDismiss: restoreFocus) { request in
            CachedMusicRemoval(request: request, selection: $removing)
        }
    }

    private func songList(_ tracks: [CachedMusicTrack]) -> some View {
        List {
            if !tracks.isEmpty { summary(tracks.count) }
            ForEach(tracks) { track in
                CachedMusicRow(track: track, play: play, focus: $focused) { [id = track.id] in
                    guard scenePhase == .active, removing == nil,
                          let index = tracks.firstIndex(where: { $0.id == id }) else { return }
                    let neighbor = tracks.dropFirst(index + 1).first ?? tracks.prefix(index).last
                    returnTo = (id, neighbor?.id)
                    removing = CachedMusicRequest(track: id)
                }
            }
        }
        .listStyle(.plain)
        .wharfEmptyState(when: tracks.isEmpty, listIsEmpty: true) {
            emptyState.accessibilityFocused($emptyFocused)
        }
    }

    private func summary(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(count == 1 ? LocalizedStringKey("1 track") : "\(count) tracks")
            if play != nil { Text("Play these tracks offline while they’re on this device.") }
        }
        .foregroundStyle(WharfColor.mutedForeground)
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 12, trailing: 20))
        .listRowSeparator(.hidden)
    }

    @ViewBuilder private var emptyState: some View {
        if model.offlinePlayback.limitBytes == 0 {
            WharfEmptyState("Music Cache Is Off", systemImage: "headphones",
                            description: Text("Choose a limit in Storage to cache music as you play it.")) {
                Button("Open Storage") {
                    if play == nil { dismiss() } else { showingStorage = true }
                }
                .buttonStyle(.wharfPrimaryInline)
            }
        } else {
            WharfEmptyState("No Cached Music", systemImage: "headphones",
                            description: Text("Wharf lists tracks here once it has a complete copy for offline playback."))
        }
    }

    private func restoreFocus() {
        guard scenePhase == .active, removing == nil, let returnTo else { return }
        self.returnTo = nil
        guard !model.offlinePlayback.loadFailed else { return }
        let ids = model.cachedMusicEntries.map(\.id)
        focused = [returnTo.target, returnTo.neighbor].compactMap { $0 }.first(where: ids.contains) ?? ids.first
        emptyFocused = ids.isEmpty
    }
}

/// Only visible rows and the confirmation decode a tiny, sanitized JPEG. No
/// file lookup, retained image state or late artwork callback across copies.
private struct CachedMusicSleeve: View {
    let track: CachedMusicTrack
    var body: some View {
        MusicSleeve(image: track.image, side: 52, radius: 9)
    }
}

private struct CachedMusicRow: View {
    let track: CachedMusicTrack
    let play: ((UUID) -> Void)?
    let focus: AccessibilityFocusState<UUID?>.Binding
    let remove: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var large: Bool { dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        HStack(alignment: large ? .top : .center, spacing: 4) {
            if let play {
                Button { play(track.id) } label: { details }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play \(track.title)")
                    .accessibilityValue(Text(verbatim: track.spokenDetail))
                    .accessibilityHint("Plays the cached copy without connecting to the server.")
                    .accessibilityFocused(focus, equals: track.id)
                    .accessibilityAction(named: Text("Remove from Cache")) { remove() }
                Menu {
                    Button("Remove from Cache", systemImage: "trash", role: .destructive, action: remove)
                        .accessibilityValue(Text(verbatim: track.spokenIdentity))
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Music Options")
                .accessibilityValue(Text(verbatim: track.spokenIdentity))
            } else {
                details.accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: track.title))
                    .accessibilityValue(Text(verbatim: track.spokenDetail))
                    .accessibilityFocused(focus, equals: track.id)
                    .accessibilityAction(named: Text("Remove from Cache")) { remove() }
                Button(role: .destructive, action: remove) {
                    Image(systemName: "trash").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove from Cache")
                .accessibilityValue(Text(verbatim: track.spokenIdentity))
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 12))
        .swipeActions(allowsFullSwipe: false) {
            // Don't let List animate a deletion before the confirmation.
            Button("Remove from Cache", systemImage: "trash", action: remove)
                .tint(WharfColor.error)
                .accessibilityValue(Text(verbatim: track.spokenIdentity))
        }
    }

    private var details: some View {
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                           : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            CachedMusicSleeve(track: track)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: track.title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(large ? nil : 2).truncationMode(.middle)
                if let artist = track.artist { Text(verbatim: artist) }
                if large { duration }
                if let distinction = track.distinction { Text(verbatim: distinction) }
            }
            .font(.footnote)
            .foregroundStyle(WharfColor.mutedForeground)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !large { duration }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var duration: some View {
        if let duration = track.duration {
            Text(verbatim: duration).font(.footnote.monospacedDigit())
                .foregroundStyle(WharfColor.mutedForeground).fixedSize()
        }
    }
}

/// Re-resolve the requested ID inside the sheet, not from the presenting
/// row's closure. Revocation, purge, Clear and Off also retire this content.
private struct CachedMusicRemoval: View {
    let request: CachedMusicRequest
    @Binding var selection: CachedMusicRequest?
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var liveTrack: CachedMusicTrack? {
        guard scenePhase == .active, !model.offlinePlayback.loadFailed else { return nil }
        return request.resolve(in: CachedMusicTrack.rows(from: model.cachedMusicEntries), current: selection)
    }

    var body: some View {
        let track = liveTrack
        NavigationStack {
            ScrollView {
                if let track {
                    VStack(spacing: 16) {
                        CachedMusicSleeve(track: track)
                        VStack(spacing: 6) {
                            Text("Remove “\(track.title)” from Cache?").font(.title2.bold())
                            if let artist = track.artist { Text(verbatim: artist) }
                            if let duration = track.duration { Text(verbatim: duration).monospacedDigit() }
                            if let distinction = track.distinction { Text(verbatim: distinction) }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Remove “\(track.title)” from Cache?")
                        .accessibilityValue(Text(verbatim: track.spokenDetail))
                        .accessibilityAddTraits(.isHeader)
                        Text("This removes the temporary copy. The original and any downloaded copy stay where they are.")
                            .foregroundStyle(WharfColor.mutedForeground)
                        Button(role: .destructive) {
                            guard liveTrack != nil else { return }
                            selection = nil
                            model.offlinePlayback.remove(request.track)
                        } label: {
                            Text("Remove from Cache").font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .tint(WharfColor.error)
                        .accessibilityValue(Text(verbatim: track.spokenIdentity))
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        if selection == request { selection = nil }
                    }
                }
            }
        }
        .background { MediaLibraryPrivacy(libraryVisible: true) }
        .privacySensitive()
        .opacity(track == nil ? 0 : 1)
        .accessibilityHidden(track == nil)
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .onChange(of: track == nil, initial: true) { _, missing in
            if missing && selection == request { selection = nil }
        }
    }
}
