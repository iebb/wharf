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
    // The Music shortcut, not an account or a track. It survives replacement
    // of the iPad detail column, even if the playing copy has been cleared.
    static let anchor = UUID()
    let focus: AccessibilityFocusState<UUID?>.Binding
    @Binding var playerReturn: UUID?
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.scenePhase) private var scenePhase
    private struct Session: Identifiable { let id = UUID() }
    @State private var session: Session?
    @State private var selection: CachedMusicRequest?
    @State private var opening: CachedMusicRequest?
    @State private var issue: Issue?
    @State private var appeared = false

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
        let count = appeared && scenePhase == .active && !model.offlinePlayback.loadFailed
            ? model.cachedMusicEntries.count : nil
        Button { session = Session() } label: {
            HStack(spacing: 12) {
                Image(systemName: "headphones").font(.title3).frame(width: 24).accessibilityHidden(true)
                Text("Cached Music").font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if opening != nil || selection != nil {
                    ProgressView()
                } else {
                    if let count {
                        Text(count, format: .number)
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
        .accessibilityLabel("Cached Music")
        .accessibilityValue(count.map { $0 == 1 ? Text("1 track") : Text("\($0) tracks") } ?? Text(""))
        .accessibilityIdentifier("cached-music")
        .accessibilityFocused(focus, equals: Self.anchor)
        .onAppear { appeared = true }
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
                focus.wrappedValue = Self.anchor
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
            Button("OK", role: .cancel) { focus.wrappedValue = Self.anchor }
        } message: { issue in
            switch issue {
            case .missing: Text("To play this track offline, cache it again from its original location.")
            case .failed: Text("Try again.")
            case .unavailable: EmptyView()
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
            playerReturn = Self.anchor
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
        tags = Tags(title: Self.fold(self.title), artist: self.artist.map(Self.fold), seconds: seconds)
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

    private let tags: Tags

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    /// Reuse the displayed, already folded tags used to distinguish copies.
    /// Preserve source order, labels and IDs; never search paths or filenames
    /// unless the filename itself supplied the displayed fallback title.
    static func matching(_ query: String, in tracks: [Self]) -> [Self] {
        let terms = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return tracks }
        return tracks.filter { track in
            terms.allSatisfy { word in
                track.tags.title.contains(word) || track.tags.artist?.contains(word) == true
            }
        }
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

/// Retain only the visible order's IDs across removal, never a title or artwork.
/// Cancel returns to the target; otherwise prefer a following row, then a prior one.
struct CachedMusicReturnAnchor {
    private let candidates: [UUID]

    init?(target: UUID, in order: [UUID]) {
        guard let index = order.firstIndex(of: target) else { return nil }
        candidates = Array(order[index...]) + Array(order[..<index].reversed())
    }

    func resolve(in current: [UUID]) -> UUID? {
        let live = Set(current)
        return candidates.first(where: live.contains) ?? current.first
    }
}

/// Settings manages copies without starting playback under the Settings sheet.
/// Only Music supplies a play action, scoped to one owner-approved snapshot ID.
struct CachedMusicList: View {
    var play: ((UUID) -> Void)? = nil
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingStorage = false

    var body: some View {
        let failed = model.offlinePlayback.loadFailed
        let snapshot = model.cachedMusicSnapshot
        // Resolve permissions and distinguish copies above the view that owns
        // the query. Keystrokes neither refresh the store nor read owner files.
        CachedMusicContents(tracks: failed ? [] : CachedMusicTrack.rows(from: snapshot.entries),
                            failed: failed, play: play, showingStorage: $showingStorage)
            .id(snapshot.owners)
            // The footer leaves the hierarchy during search. Reconcile on
            // entering the list, not on every return from a filtered result.
            .onAppear { model.reconcileCachedMusic() }
            .background { MediaLibraryPrivacy(libraryVisible: true) }
            .privacySensitive()
            .opacity(scenePhase == .active ? 1 : 0)
            .accessibilityHidden(scenePhase != .active)
            .navigationTitle("Cached Music")
            .toolbar {
                if play != nil && (failed || model.offlinePlayback.limitBytes > 0) {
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
    }
}

private struct CachedMusicContents: View {
    let tracks: [CachedMusicTrack]
    let failed: Bool
    let play: ((UUID) -> Void)?
    @Binding var showingStorage: Bool
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var query = ""
    @FocusState private var editing: Bool
    @State private var removing: CachedMusicRequest?
    @State private var returnTo: CachedMusicReturnAnchor?
    @State private var controlsHeight: CGFloat = 88
    @AccessibilityFocusState private var focused: UUID?
    @AccessibilityFocusState private var emptyFocused: Bool

    private var canSearch: Bool { play != nil && !tracks.isEmpty && !failed }
    private var searching: Bool { canSearch && (editing || query.contains { !$0.isWhitespace }) }

    private func contents(_ matches: [CachedMusicTrack]) -> some View {
        GeometryReader { bounds in
            VStack(spacing: 0) {
                if !failed {
                    if canSearch { searchField }
                    songList(matches, width: bounds.size.width)
                    if !searching { Divider() }
                }
                if !searching {
                    ScrollView {
                        CachedMusicStorage(placement: .list)
                            .padding(.horizontal, 4)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if height > 0 { controlsHeight = height }
                            }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: failed ? bounds.size.height : min(controlsHeight, bounds.size.height / 2))
                }
            }
        }
    }

    var body: some View {
        let matches = CachedMusicTrack.matching(query, in: tracks)
        ScrollViewReader { proxy in
            contents(matches)
                .onChange(of: query) { _, _ in
                    if !searching { proxy.scrollTo("cached-music-summary", anchor: .top) }
                    else if let first = matches.first { proxy.scrollTo(first.id, anchor: .top) }
                }
                .sheet(item: $removing, onDismiss: { restoreFocus(using: proxy) }) { request in
                    CachedMusicRemoval(request: request, selection: $removing)
                }
        }
        .navigationBarTitleDisplayMode(searching ? .inline : .large)
        .onChange(of: canSearch) { _, enabled in
            if !enabled { editing = false; query = "" }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { editing = false; removing = nil; returnTo = nil }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(WharfColor.mutedForeground).accessibilityHidden(true)
                TextField("Search by title or artist", text: $query,
                          prompt: Text("Search by title or artist").foregroundColor(WharfColor.mutedForeground))
                    .font(.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($editing)
                    .onSubmit { editing = false }
                    .accessibilityLabel("Search by title or artist")
                    .accessibilityIdentifier("cached-music-search")
            }
            .padding(.leading, 12)
            .padding(.trailing, query.isEmpty ? 12 : 0)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .onTapGesture { editing = true }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Label("Clear Search", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 18))
                        .foregroundStyle(WharfColor.mutedForeground)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("cached-music-search-clear")
            }
        }
        .accessibilityElement(children: .contain)
        .background(Color(reduceTransparency ? UIColor.secondarySystemBackground : UIColor.secondarySystemFill),
                    in: Capsule())
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func songList(_ tracks: [CachedMusicTrack], width: CGFloat) -> some View {
        List {
            if !tracks.isEmpty && !searching { summary(tracks.count).id("cached-music-summary") }
            ForEach(tracks) { track in
                CachedMusicRow(track: track, width: width, play: play, focus: $focused) { [id = track.id] in
                    guard scenePhase == .active, removing == nil, !model.offlinePlayback.loadFailed,
                          model.cachedMusicEntries.contains(where: { $0.id == id }),
                          let anchor = CachedMusicReturnAnchor(target: id, in: tracks.map(\.id)) else { return }
                    editing = false
                    returnTo = anchor
                    removing = CachedMusicRequest(track: id)
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
        .wharfEmptyState(when: tracks.isEmpty, listIsEmpty: true) {
            if canSearch {
                noResults
            } else {
                emptyState.accessibilityFocused($emptyFocused)
            }
        }
    }

    private var clearSearch: some View {
        Button("Clear Search") { editing = false; query = "" }
            .buttonStyle(.wharfPrimaryInline)
            .accessibilityIdentifier("cached-music-reset")
    }

    private var noResults: some View {
        GeometryReader { space in
            if space.size.height < 200 {
                ScrollView {
                    VStack(spacing: 8) {
                        Text("No Results").font(.headline).accessibilityAddTraits(.isHeader)
                            .accessibilityFocused($emptyFocused)
                        clearSearch
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, minHeight: space.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                WharfEmptyState("No Results", systemImage: "magnifyingglass") { clearSearch }
                    .frame(width: space.size.width, height: space.size.height)
                    .accessibilityFocused($emptyFocused)
            }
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
                            description: Text("Choose a limit in Storage before you cache a track.")) {
                Button("Open Storage") {
                    if play == nil { dismiss() } else { showingStorage = true }
                }
                .buttonStyle(.wharfPrimaryInline)
            }
        } else {
            WharfEmptyState("No Cached Music", systemImage: "headphones",
                            description: Text("Add a Telegram track to a local playlist or choose Cache for Offline Playback in the track’s menu."))
        }
    }

    private var liveMatches: [UUID] {
        CachedMusicTrack.matching(query, in: CachedMusicTrack.rows(from: model.cachedMusicEntries)).map(\.id)
    }

    private func restoreFocus(using proxy: ScrollViewProxy) {
        guard scenePhase == .active, removing == nil, let returnTo else { return }
        self.returnTo = nil
        guard !model.offlinePlayback.loadFailed,
              UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning else { return }
        guard let id = returnTo.resolve(in: liveMatches) else {
            emptyFocused = true
            return
        }
        // The next row may not have been visible before the sheet was dismissed.
        proxy.scrollTo(id)
        Task { @MainActor in
            await Task.yield()
            guard scenePhase == .active, removing == nil, !model.offlinePlayback.loadFailed,
                  liveMatches.contains(id) else { return }
            focused = id
        }
    }
}

/// Only visible rows and the confirmation decode a tiny, sanitized JPEG. No
/// file lookup, retained image state or late artwork callback across copies.
private struct CachedMusicSleeve: View {
    let track: CachedMusicTrack
    var body: some View {
        MusicSleeve(image: track.image, side: 52, radius: 9).accessibilityHidden(true)
    }
}

private struct CachedMusicRow: View {
    let track: CachedMusicTrack
    let width: CGFloat
    let play: ((UUID) -> Void)?
    let focus: AccessibilityFocusState<UUID?>.Binding
    let remove: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var titleWidth: CGFloat = 140

    // Reserve 32 for insets, 48 for More and its gap, 64 for the cover and
    // its gap. Move the time below the title before moving the art above it.
    private var large: Bool { dynamicTypeSize.isAccessibilitySize || width < 144 + titleWidth }
    private var stackedDuration: Bool { large || dynamicTypeSize >= .xxxLarge || width < 210 + titleWidth }

    var body: some View {
        HStack(alignment: large ? .top : .center, spacing: 4) {
            if let play {
                Button { play(track.id) } label: { details }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play \(track.title)")
                    .accessibilityValue(Text(verbatim: track.spokenDetail))
                    .accessibilityHint("Plays the cached copy offline.")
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
                .tint(WharfColor.error)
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
                if stackedDuration { duration }
                if let distinction = track.distinction { Text(verbatim: distinction) }
            }
            .font(.footnote)
            .foregroundStyle(WharfColor.mutedForeground)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !stackedDuration { duration }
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
    @EnvironmentObject private var viewer: ViewerCenter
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
                        if model.offlinePlayback.hasAdmittedWriter {
                            Text("This also stops the current cache transfer.").foregroundStyle(WharfColor.mutedForeground)
                        }
                        if viewer.playback.offlineEntryID == track.id && viewer.playback.isPlaying {
                            Text("The current track will keep playing.").foregroundStyle(WharfColor.mutedForeground)
                        }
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
