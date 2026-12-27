import Combine
import SwiftUI
import WharfTelegram

// MARK: - Track commands

struct PlaylistTrackRequest: Identifiable, Sendable {
    enum Destination: Sendable { case create, choose }
    let id = UUID()
    let destination: Destination
    let track: LocalPlaylistTrack?
}

struct PlaylistTrackActions: View {
    let title: String
    let choose: (PlaylistTrackRequest.Destination) -> Void

    var body: some View {
        Button("Add to Local Playlist", systemImage: "text.badge.plus") { choose(.choose) }
            .accessibilityHint("Choose or create a playlist for this track.")
            .accessibilityIdentifier("playlist-add")
    }
}

struct PlaylistReceipt: Identifiable {
    let id = UUID()
    let track: LocalPlaylistTrack
    let playlistID: UUID
}

/// A successful nested save ends Copy. Deliver the receipt on the original
/// surface only after both sheets are gone; Cancel leaves the folder intact.
private struct PlaylistCopySheet: ViewModifier {
    @Binding var plan: TransferPlan?
    @Binding var receipt: PlaylistReceipt?
    @State private var pending: PlaylistReceipt?
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content.sheet(item: $plan, onDismiss: {
            if phase == .active, let pending { receipt = pending }
            pending = nil
        }) { selected in
            DestinationPicker(plan: selected, playlistSaved: { track, id in
                guard selected.id == plan?.id else { return }
                pending = PlaylistReceipt(track: track, playlistID: id)
            })
        }
        .onChange(of: phase) { _, phase in if phase != .active { pending = nil } }
    }
}

extension EnvironmentValues {
    @Entry fileprivate var playlistConfirmation: String? = nil
}

extension View {
    func copyDestinationSheet(_ plan: Binding<TransferPlan?>, receipt: Binding<PlaylistReceipt?>) -> some View {
        modifier(PlaylistCopySheet(plan: plan, receipt: receipt))
    }

    func playlistTrackSheet(_ request: Binding<PlaylistTrackRequest?>, inPlayer: Bool = false,
                            receipt: Binding<PlaylistReceipt?> = .constant(nil),
                            onSaved: ((PlaylistReceipt?) -> Void)? = nil,
                            onDismiss: @escaping () -> Void = {}) -> some View {
        modifier(PlaylistTrackSheet(request: request, inPlayer: inPlayer, receipt: receipt,
                                    onSaved: onSaved, onDismiss: onDismiss))
    }
}

private struct PlaylistPrivacy: ViewModifier {
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .tint(PlaylistStyle.accent)
            .presentationBackground(PlaylistStyle.page)
            .background { MediaLibraryPrivacy(libraryVisible: true) }
            .privacySensitive()
            .opacity(phase == .active ? 1 : 0)
            .accessibilityHidden(phase != .active)
    }
}

struct PlaylistConfirmation: View {
    var aboveList = false
    @Environment(\.playlistConfirmation) private var message
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        if let message {
            Text(verbatim: message).font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center).lineLimit(aboveList ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(opaque ? AnyShapeStyle(Color(.secondarySystemBackground)) : AnyShapeStyle(.regularMaterial),
                            in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, aboveList ? 14 : 4)
                .privacySensitive().allowsHitTesting(false).accessibilityHidden(true)
                .background { MediaLibraryPrivacy(libraryVisible: true) }
        }
    }
}

private struct PlaylistTrackSheet: ViewModifier {
    @Binding var request: PlaylistTrackRequest?
    let inPlayer: Bool
    @Binding var receipt: PlaylistReceipt?
    let onSaved: ((PlaylistReceipt?) -> Void)?
    let onDismiss: () -> Void
    @EnvironmentObject private var viewer: ViewerCenter
    @State private var playerRequest: UUID?
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var phase
    // Completion must survive a scene transition during dismissal. The
    // identifying receipt, unlike this flag, is cleared on loss of focus.
    @State private var committed = false
    @State private var saved: PlaylistReceipt?
    @State private var notice: PlaylistReceipt?
    @State private var expired = false
    @State private var failed = false

    private var message: String? {
        guard let notice, phase == .active, notice.track.isCurrent(in: model),
              let list = model.localPlaylists.playlists.first(where: { $0.id == notice.playlistID }),
              list.tracks.contains(where: { $0.hasSameSource(as: notice.track) }) else { return nil }
        return String(localized: "Added “\(notice.track.title)” to “\(list.name)”.")
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if !inPlayer, message != nil {
                    PlaylistConfirmation(aboveList: true)
                        .frame(maxWidth: .infinity)
                        .background(.background)
                }
            }
            .environment(\.playlistConfirmation, message)
            .sheet(item: $request, onDismiss: {
                guard request == nil else { return }
                onDismiss()
                if committed, let onSaved {
                    onSaved(phase == .active ? saved : nil)
                } else if phase == .active {
                    notice = saved
                    failed = expired
                }
                if let playerRequest {
                    viewer.endPlayerPlaylist(playerRequest, receipt: phase == .active ? saved : nil)
                    self.playerRequest = nil
                }
                committed = false
                saved = nil
                expired = false
            }) { choice in
                NavigationStack {
                    if let track = choice.track, track.canStartPlaylistDraft(in: model) {
                        PlaylistLoadGate {
                            PlaylistTrackForm(track: track, destination: choice.destination) { id in
                                guard request?.id == choice.id else { return }
                                committed = true
                                if phase == .active { saved = PlaylistReceipt(track: track, playlistID: id) }
                                request = nil
                            }
                        }
                    } else {
                        Color.clear.onAppear { expire(choice) }
                    }
                }
                .modifier(PlaylistPrivacy())
            }
            .alert("Can’t Add This Track", isPresented: $failed) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Wharf can’t verify the original track. Choose another track.")
            }
            .onChange(of: receipt?.id, initial: inPlayer) { _, _ in
                guard let receipt else { return }
                self.receipt = nil
                if phase == .active, request == nil { notice = receipt }
            }
            .task(id: notice?.id) {
                guard !Task.isCancelled, let message else { return }
                AccessibilityNotification.Announcement(message).post()
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { notice = nil }
            }
            .onChange(of: phase) { _, phase in
                if phase != .active { saved = nil; notice = nil; expired = false }
            }
            .onChange(of: request?.id) { _, id in
                guard let id else { return }
                notice = nil
                if inPlayer {
                    playerRequest = id
                    viewer.beginPlayerPlaylist(id)
                }
            }
            .onDisappear { notice = nil }
            .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramSignedOut)) { event in
                guard let id = event.object as? UUID else { return }
                if request?.track?.connection == id { request = nil }
                if saved?.track.connection == id { saved = nil }
                if notice?.track.connection == id { notice = nil }
            }
            .onReceive(NotificationCenter.default.publisher(for: TelegramAudioRendition.invalidated)
                .receive(on: DispatchQueue.main)) { _ in
                if let request, request.track?.isCurrent(in: model) == false { expire(request) }
                if notice?.track.isCurrent(in: model) == false { notice = nil }
            }
    }

    private func expire(_ choice: PlaylistTrackRequest) {
        guard choice.id == request?.id else { return }
        expired = true
        request = nil
    }
}

private struct PlaylistLoadGate<Content: View>: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showProgress = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        let store = model.localPlaylists
        if store.isRestoring {
            ProgressView("Loading Playlists…").opacity(showProgress ? 1 : 0)
                .task {
                    showProgress = false
                    try? await Task.sleep(for: .milliseconds(300))
                    if !Task.isCancelled { showProgress = true }
                }
        } else if store.loadFailed {
            WharfEmptyState("Couldn’t Load Playlists", systemImage: "exclamationmark.triangle") {
                Button("Try Again") { store.retry() }.buttonStyle(.wharfPrimaryInline)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
            }
        } else {
            content()
        }
    }
}

private struct PlaylistIssue {
    let title: Text
    let message: Text?

    init(_ error: Error, failure: LocalizedStringKey = "Couldn’t Save Playlist", playing: Bool = false,
         destination: String? = nil) {
        let issue = error as? LocalPlaylistError ?? .saveFailed
        switch issue {
        case .duplicateTrack:
            title = destination.map { Text("Already in “\($0)”") } ?? Text("Already Added")
            message = nil
        case .unavailable where !playing:
            title = Text("Can’t Add This Track")
            message = Text("Wharf can’t verify the original track. Choose another track.")
        default:
            switch issue {
            case .changed: title = Text("Track Has Changed")
            case .unavailable, .offline: title = Text("Track Unavailable")
            case .playlistUnavailable: title = Text("Playlist Unavailable")
            default: title = Text(failure)
            }
            message = Text(verbatim: issue.localizedDescription)
        }
    }
}

private extension View {
    func playlistIssue(_ issue: Binding<PlaylistIssue?>) -> some View {
        alert(issue.wrappedValue?.title ?? Text(""), isPresented: Binding(
            get: { issue.wrappedValue != nil }, set: { if !$0 { issue.wrappedValue = nil } }
        ), presenting: issue.wrappedValue) { _ in
            Button("OK", role: .cancel) { }
        } message: { problem in problem.message }
    }
}

private struct PlaylistTrackForm: View {
    let track: LocalPlaylistTrack
    let destination: PlaylistTrackRequest.Destination
    let saved: (UUID) -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var adding: UUID?
    @State private var issue: PlaylistIssue?

    var body: some View {
        if destination == .create || model.localPlaylists.playlists.isEmpty {
            PlaylistNameEditor(track: track, saved: saved)
        } else {
            List {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Add to Local Playlist")
                        .font(.largeTitle.bold()).fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    PlaylistDraftPreview(track: track)
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 12, trailing: 20))
                .listRowSeparator(.hidden)
                Button("Create a Local Playlist", systemImage: "plus") { creating = true }
                    .font(.body.weight(.medium)).frame(minHeight: 55)
                    .listRowInsets(PlaylistStyle.rowInsets)
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    .accessibilityHint("Starts a playlist with \(track.title).")
                    .accessibilityIdentifier("playlist-create")
                ForEach(model.localPlaylists.playlists) { playlist in
                    destinationRow(playlist)
                        .listRowInsets(PlaylistStyle.rowInsets)
                }
            }
            .playlistListStyle()
            .disabled(adding != nil)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel", role: .cancel) { dismiss() }.disabled(adding != nil)
                        .accessibilityIdentifier("playlist-cancel")
                }
            }
            .interactiveDismissDisabled(adding != nil)
            .playlistIssue($issue)
            .navigationDestination(isPresented: $creating) {
                // Cancel pops back to the chooser. A successful save still
                // finishes the original Add request, just as a first list does.
                PlaylistNameEditor(track: track, saved: saved)
                    .navigationBarBackButtonHidden()
            }
        }
    }

    @ViewBuilder private func destinationRow(_ playlist: LocalPlaylist) -> some View {
        if playlist.tracks.contains(where: { $0.hasSameSource(as: track) }) {
            HStack {
                PlaylistLabel(playlist: playlist, alreadyAdded: true)
                Image(systemName: "checkmark").foregroundStyle(PlaylistStyle.accent)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: playlist.name))
            .accessibilityValue("\(playlist.trackCount), Already Added")
            .accessibilityIdentifier("playlist-already-added-\(playlist.id.uuidString)")
        } else {
            Button {
                guard adding == nil else { return }
                adding = playlist.id
                Task {
                    defer { adding = nil }
                    do {
                        try await model.localPlaylists.add(track, to: playlist.id)
                        saved(playlist.id)
                    } catch {
                        issue = PlaylistIssue(error, failure: "Couldn’t Add Track", destination: playlist.name)
                    }
                }
            } label: {
                HStack {
                    PlaylistLabel(playlist: playlist)
                    if adding == playlist.id { ProgressView() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: playlist.name))
            .accessibilityValue(Text(verbatim: playlist.trackCount))
            .accessibilityHint("Adds \(track.title) to this playlist.")
            .accessibilityIdentifier("playlist-add-destination-\(playlist.id.uuidString)")
        }
    }
}

// MARK: - Create and rename

private struct PlaylistNameEditor: View {
    let track: LocalPlaylistTrack?
    let renaming: UUID?
    let saved: (UUID) -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dynamicTypeSize) private var textSize
    @FocusState private var focused: Bool
    @State private var name: String
    @State private var selection: TextSelection?
    @State private var saving = false
    @State private var validation: String?
    @State private var issue: PlaylistIssue?

    init(track: LocalPlaylistTrack? = nil, rename: LocalPlaylist? = nil, saved: @escaping (UUID) -> Void) {
        self.track = track
        renaming = rename?.id
        self.saved = saved
        _name = State(initialValue: rename?.name ?? "")
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nameError: String? {
        if trimmed.count > 80 { return String(localized: "Use 80 characters or fewer.") }
        if trimmed.utf8.count > 1024 { return LocalPlaylistError.invalidName.localizedDescription }
        return validation
    }

    var body: some View {
        let title: LocalizedStringKey = renaming == nil ? "Create a Local Playlist" : "Rename Playlist"
        // Keep the title above the keyboard-driven scroll and the same focused field across turns.
        let compactDraft = track != nil && heightClass == .compact && !textSize.isAccessibilitySize
        let layout = compactDraft ? AnyLayout(HStackLayout(spacing: 20))
                                  : AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
        ScrollView {
            layout {
                if !compactDraft {
                    Text(title)
                        .font(.largeTitle.bold()).fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
                if let track {
                    PlaylistDraftPreview(track: track, first: true)
                }
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Playlist Name", text: $name, selection: $selection)
                        .focused($focused).autocorrectionDisabled()
                        .submitLabel(.done).onSubmit(submit)
                        .padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 48)
                        .background(PlaylistStyle.inset, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("Playlist Name")
                        .accessibilityIdentifier("playlist-name")
                        .onChange(of: name) { validation = nil }
                        .allowsHitTesting(!saving)
                    if let nameError {
                        Text(verbatim: nameError).font(.footnote).foregroundStyle(PlaylistStyle.error)
                    }
                    if renaming == nil && track == nil {
                        Text("The playlist stays on this device.")
                            .font(.footnote).foregroundStyle(PlaylistStyle.secondary)
                    }
                }
            }
            .frame(maxWidth: compactDraft ? .infinity : 520, alignment: .leading)
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity)
        .background(PlaylistStyle.page)
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle(compactDraft ? title : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                    .accessibilityIdentifier("playlist-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView() }
                else {
                    Button("Save", action: submit).disabled(trimmed.isEmpty || nameError != nil)
                        .accessibilityIdentifier("playlist-save")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .playlistIssue($issue)
        .task {
            // Don't scroll the first track or its download note behind the keyboard.
            focused = track == nil
            if renaming != nil { selection = TextSelection(range: name.startIndex..<name.endIndex) }
        }
    }

    private func submit() {
        guard !saving else { return }
        let value = trimmed
        guard !value.isEmpty else { reject(LocalPlaylistError.invalidName.localizedDescription); return }
        if let nameError { reject(nameError); return }
        saving = true
        Task {
            defer { saving = false }
            do {
                if let renaming {
                    try await model.localPlaylists.rename(renaming, to: value)
                    saved(renaming)
                } else {
                    let id = try await model.localPlaylists.create(name: value, adding: track)
                    saved(id)
                }
            } catch let error as LocalPlaylistError where error == .duplicateName || error == .invalidName {
                reject(error.localizedDescription)
            } catch {
                issue = PlaylistIssue(error)
            }
        }
    }

    private func reject(_ message: String) {
        validation = message
        focused = true
        AccessibilityNotification.Announcement(message).post()
    }
}

// MARK: - Music

private extension LocalPlaylist {
    var trackCount: String {
        tracks.count == 1 ? String(localized: "1 track") : String(localized: "\(tracks.count) tracks")
    }
}

/// The history list can recycle a shortcut while the current song changes.
/// The library, not its cell, owns the presentation through dismissal.
struct PlaylistLibraryPresentation {
    struct Session: Identifiable {
        let id = UUID()
        var initialPlaylist: UUID?
    }
    var session: Session?
    var startingPlayback = false
}

struct LocalPlaylistSection: View {
    let style: MusicHomeShortcut.Style
    @Binding var presentation: PlaylistLibraryPresentation
    let focused: AccessibilityFocusState<Bool>.Binding

    var body: some View {
        Button {
            guard presentation.session == nil, !presentation.startingPlayback else { return }
            presentation.session = .init()
        } label: {
            MusicHomeShortcut(title: "Playlists", icon: "music.note.list", style: style,
                              busy: presentation.startingPlayback)
        }
        .buttonStyle(.plain)
        .disabled(presentation.startingPlayback)
        .accessibilityLabel("Playlists")
        .accessibilityIdentifier("playlists")
        .accessibilityFocused(focused)
    }
}

struct PlaylistLibraryPresenter: ViewModifier {
    @Binding var presentation: PlaylistLibraryPresentation
    let focused: AccessibilityFocusState<Bool>.Binding
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.scenePhase) private var phase
    @State private var selection: Selection?
    @State private var opening: Selection?
    @State private var issue: PlaylistIssue?

    private struct Selection: Equatable {
        let playlist: UUID
        let order: [UUID]
        let start: UUID?
    }

    func body(content: Content) -> some View {
        content.sheet(item: $presentation.session, onDismiss: {
            guard presentation.session == nil, phase == .active else { return }
            if let selection {
                opening = selection
                self.selection = nil
            } else { focused.wrappedValue = true }
        }) { session in
            PlaylistIndex(selected: session.initialPlaylist) { playlist, trackID in
                guard presentation.session?.id == session.id, selection == nil, phase == .active else { return }
                selection = Selection(playlist: playlist.id, order: playlist.tracks.map(\.id), start: trackID)
                presentation.startingPlayback = true
                presentation.session = nil
            }
            .id(session.id)
            .modifier(PlaylistPrivacy())
        }
        .onChange(of: phase) { _, new in
            if new != .active {
                selection = nil
                opening = nil
                presentation.startingPlayback = false
            }
        }
        .task(id: opening) { [opening] in
            // The phone player needs this sheet dismissed. On iPad it replaces
            // the column, so never begin an open from a playlist row's task.
            guard let opening else { return }
            defer {
                if self.opening == opening {
                    self.opening = nil
                    presentation.startingPlayback = false
                }
            }
            guard phase == .active, viewer.surface == nil else { return }
            do {
                try Task.checkCancellation()
                guard let list = model.localPlaylists.playlists.first(where: { $0.id == opening.playlist }),
                      list.tracks.map(\.id) == opening.order else { throw LocalPlaylistError.playlistUnavailable }
                try await viewer.openPlaylist(list, startingAt: opening.start)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), phase == .active, viewer.surface == nil else { return }
                issue = PlaylistIssue(error, failure: "Track Unavailable", playing: true)
            }
        }
        .playlistIssue($issue)
    }
}

struct PlaylistLabel: View {
    let playlist: LocalPlaylist
    var alreadyAdded = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note.list").font(.title3).foregroundStyle(PlaylistStyle.accent)
                .frame(width: 44, height: 44)
                .background(PlaylistStyle.quiet, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: playlist.name).font(.callout.weight(.semibold)).foregroundStyle(Color.primary)
                Text(verbatim: playlist.trackCount)
                if alreadyAdded { Text("Already Added").font(.footnote) }
            }
            .font(.subheadline).foregroundStyle(PlaylistStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .multilineTextAlignment(.leading).padding(.vertical, 8).frame(minHeight: 64)
    }
}

private struct PlaylistIndex: View {
    @State private var selected: UUID?
    let play: (LocalPlaylist, UUID?) -> Void

    init(selected: UUID?, play: @escaping (LocalPlaylist, UUID?) -> Void) {
        _selected = State(initialValue: selected)
        self.play = play
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var created: UUID?
    @AccessibilityFocusState(for: .voiceOver) private var focused: UUID?
    @AccessibilityFocusState(for: .voiceOver) private var createFocused: Bool

    var body: some View {
        // Only Back or deletion closes the detail within this session.
        NavigationStack {
            PlaylistLoadGate {
                if let selected {
                    PlaylistDetail(id: selected, goBack: { self.selected = nil }, goToMusic: { dismiss() }, play: play)
                        .id(selected)
                } else {
                    index
                        .navigationTitle("Playlists")
                        .navigationBarTitleDisplayMode(.large)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { dismiss() }.accessibilityIdentifier("playlist-index-done")
                            }
                        }
                }
            }
        }
        .sheet(isPresented: $creating, onDismiss: {
            if let created {
                selected = created
                self.created = nil
            } else { createFocused = true }
        }) {
            NavigationStack {
                PlaylistNameEditor { id in
                    created = id
                    creating = false
                }
            }
            .modifier(PlaylistPrivacy())
        }
        .onChange(of: selected) { previous, current in
            guard current == nil, let previous else { return }
            let lists = model.localPlaylists.playlists
            focused = lists.first(where: { $0.id == previous })?.id ?? lists.first?.id
            createFocused = lists.isEmpty
        }
    }

    private var index: some View {
        let lists = model.localPlaylists.playlists
        return List {
            if !lists.isEmpty {
                Button("Create a Local Playlist", systemImage: "plus") { creating = true }
                    .font(.body.weight(.medium)).frame(minHeight: 55)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    .accessibilityHint("Creates an empty playlist on this device.")
                    .accessibilityIdentifier("playlist-create")
                    .accessibilityFocused($createFocused)
            }
            ForEach(lists) { list in
                Button { selected = list.id } label: {
                    HStack(spacing: 8) {
                        PlaylistLabel(playlist: list)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .accessibilityLabel(Text(verbatim: list.name))
                .accessibilityValue(Text(verbatim: list.trackCount))
                .accessibilityIdentifier("playlist-row-\(list.id.uuidString)")
                .accessibilityFocused($focused, equals: list.id)
            }
        }
        .playlistListStyle()
        .wharfEmptyState(when: lists.isEmpty, listIsEmpty: true) {
            WharfEmptyState("No Playlists", systemImage: "music.note.list",
                            description: Text("Create a playlist here or start one from a track’s menu.")) {
                Button("Create a Local Playlist") { creating = true }
                    .buttonStyle(.wharfPrimaryInline)
                    .accessibilityHint("Creates an empty playlist on this device.")
                    .accessibilityIdentifier("playlist-create")
                    .accessibilityFocused($createFocused)
            }
        }
    }
}

// MARK: - Playlist detail

/// A playable stream belongs in the queue even if it isn't ready offline.
/// Keep the first eligible ID so Play never has to guess a replacement.
struct PlaylistPlaybackSummary {
    let firstID: UUID?
    let playable: Int
    let readyOffline: Int
    let isPartial: Bool

    @MainActor init(_ playlist: LocalPlaylist, available: Set<UUID>, model: AppModel) {
        let tracks = playlist.tracks.filter { available.contains($0.id) && $0.isCurrent(in: model) }
        firstID = tracks.first?.id
        playable = tracks.count
        readyOffline = tracks.count { !$0.isTelegram || $0.cachedEntry(in: model) != nil }
        isPartial = playable < playlist.tracks.count
    }
}

private struct PlaylistDetail: View {
    let id: UUID
    let goBack: () -> Void
    let goToMusic: () -> Void
    let play: (LocalPlaylist, UUID?) -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var editing = false
    @State private var renaming = false
    @State private var showingStorage = false
    @State private var deleting = false
    @State private var writing = false
    @State private var issue: PlaylistIssue?
    @State private var availability: (check: Check, ids: Set<UUID>)?
    @State private var permissionRevision: UInt = 0
    @AccessibilityFocusState(for: .voiceOver) private var focused: UUID?
    @AccessibilityFocusState(for: .voiceOver) private var goFocused: Bool

    private var playlist: LocalPlaylist? { model.localPlaylists.playlists.first { $0.id == id } }
    private var guidance: Text { Text("Open a track’s menu and choose Add to Local Playlist.") }

    private struct Check: Equatable {
        let playlist: LocalPlaylist
        let offline: Bool
        let permissionRevision: UInt
        let cachedIDs: Set<UUID>
    }

    private func availabilityCheck(_ playlist: LocalPlaylist) -> Check? {
        guard phase == .active else { return nil }
        // A verified copy can appear or be evicted while the list stays open.
        // Don't repeat filesystem checks on each byte of progress.
        var cachedIDs = Set<UUID>()
        if playlist.tracks.contains(where: \.isTelegram) {
            let cache = model.offlinePlayback
            if cache.limitBytes > 0 && !cache.loadFailed {
                cachedIDs = Set(cache.entries.map(\.id))
            }
        }
        return Check(playlist: playlist, offline: model.offline,
                     permissionRevision: permissionRevision, cachedIDs: cachedIDs)
    }

    var body: some View {
        if let playlist {
            let check = availabilityCheck(playlist)
            // Don't reuse the previous count while connectivity or cache changes are rechecked.
            let available = availability?.check == check ? availability?.ids : nil
            List {
                header(playlist, available: available)
                    .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 14, trailing: 20))
                    .environment(\.editMode, .constant(.inactive))
                    .listRowSeparator(.hidden)
                ForEach(playlist.tracks) { track in
                    trackRow(track, in: playlist, playable: available?.contains(track.id))
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                        .moveDisabled(!editing || playlist.tracks.count < 2)
                }
                .onMove { from, to in
                    guard editing else { return }
                    write {
                        try await model.localPlaylists.move(in: playlist, from: from, to: to)
                        if let index = from.first, playlist.tracks.indices.contains(index) {
                            focused = playlist.tracks[index].id
                        }
                    }
                }
            }
            .playlistListStyle()
            .environment(\.editMode, .constant(editing ? .active : .inactive))
            .disabled(writing)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { options(playlist) }
            .interactiveDismissDisabled(writing)
            .playlistIssue($issue)
            .sheet(isPresented: $renaming) {
                NavigationStack {
                    PlaylistNameEditor(rename: playlist) { _ in renaming = false }
                }
                .modifier(PlaylistPrivacy())
            }
            .sheet(isPresented: $showingStorage) {
                PlaylistStorageShortcut().modifier(PlaylistPrivacy())
            }
            .onChange(of: playlist.tracks.isEmpty) { _, empty in
                if empty { editing = false; goFocused = true }
            }
            .onReceive(model.telegramCache.permissionsChanged) { _ in
                // A browse can finish in a different pane while this detail stays visible.
                guard playlist.tracks.contains(where: { $0.isTelegram }) else { return }
                permissionRevision &+= 1
            }
            .task(id: check) {
                // Recheck on each return, even if browsing changed only the in-memory peer cache.
                availability = nil
                guard let check else { return }
                let result = await model.localPlaylists.availability(in: check.playlist)
                if !Task.isCancelled { availability = (check, result) }
            }
        } else {
            Color.clear.onAppear(perform: goBack)
        }
    }

    @ToolbarContentBuilder private func options(_ list: LocalPlaylist) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Playlists", systemImage: "chevron.backward", action: goBack)
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("playlist-back")
                .disabled(writing)
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if writing {
                ProgressView()
            } else {
                if !list.tracks.isEmpty {
                    Button(editing ? LocalizedStringKey("Done") : "Edit") { editing.toggle() }
                        .accessibilityLabel(editing ? "Done Editing" : "Edit Playlist")
                        .accessibilityIdentifier(editing ? "playlist-done-editing" : "playlist-edit")
                }
                if !editing {
                    Menu {
                        Button("Rename", systemImage: "pencil") { renaming = true }
                        Divider()
                        Button("Delete Playlist", systemImage: "trash", role: .destructive) { deleting = true }
                    } label: {
                        Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("Playlist Options")
                    .accessibilityValue(Text(verbatim: list.name))
                    .accessibilityIdentifier("playlist-options")
                    .confirmationDialog("Delete “\(list.name)”?", isPresented: $deleting, titleVisibility: .visible) {
                        Button("Delete Playlist", role: .destructive) {
                            write(failure: "Couldn’t Delete Playlist") { try await model.localPlaylists.delete(id) }
                        }
                        Button("Cancel", role: .cancel) { }
                    } message: {
                        Text("This deletes only the playlist. Your files, Telegram messages and other playlists stay as they are.")
                    }
                }
            }
        }
    }

    private func header(_ list: LocalPlaylist, available: Set<UUID>?) -> some View {
        let summary = editing ? nil : available.map { PlaylistPlaybackSummary(list, available: $0, model: model) }
        return VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: list.name).font(.largeTitle.bold()).foregroundStyle(Color.primary)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("playlist-title")
                if let summary, !list.tracks.isEmpty {
                    Text("\(list.trackCount) · \(summary.readyOffline) ready offline")
                        .accessibilityHint(summary.readyOffline < list.tracks.count && list.tracks.contains(where: \.isTelegram)
                            ? Text("Some tracks may need an internet connection.") : Text(""))
                } else {
                    Text(verbatim: list.trackCount)
                }
            }
            .font(.subheadline).foregroundStyle(PlaylistStyle.secondary)
            if list.tracks.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "music.note").font(.system(size: 48))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("No Tracks").font(.title2.bold())
                    guidance.foregroundStyle(PlaylistStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    musicButton
                        .buttonStyle(.wharfPrimary)
                        .contentShape(Rectangle())
                        .padding(.top, 8)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16).padding(.vertical, 36)
            } else if editing {
                Text("Editing this playlist won’t change Up Next.")
                    .font(.subheadline).foregroundStyle(PlaylistStyle.secondary)
            } else {
                let layout = textSize >= .xxLarge
                    ? AnyLayout(VStackLayout(spacing: 12))
                    : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    playButton(list, summary: summary)
                    musicButton.buttonStyle(PlaylistActionStyle(primary: false))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var musicButton: some View {
        Button("Go to Music", systemImage: "music.note", action: goToMusic)
            .labelStyle(.titleAndIcon)
            .accessibilityIdentifier("playlist-go-to-music")
            .accessibilityFocused($goFocused)
    }

    private func playButton(_ list: LocalPlaylist, summary: PlaylistPlaybackSummary?) -> some View {
        let partial = summary?.isPartial == true
        return Button(partial ? LocalizedStringKey("Play Available Tracks") : "Play All", systemImage: "play.fill") {
            guard let first = summary?.firstID else { return }
            play(list, partial ? first : nil)
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(PlaylistActionStyle(primary: true))
        .disabled(summary?.firstID == nil)
        .accessibilityValue(Text("\(summary?.playable ?? 0) of \(list.tracks.count) tracks"), isEnabled: partial)
        .accessibilityHint(partial ? Text("Skips unavailable tracks.") : Text("Plays this playlist in order."))
        .accessibilityIdentifier("playlist-play-all")
    }

    private func trackRow(_ track: LocalPlaylistTrack, in list: LocalPlaylist, playable: Bool?) -> some View {
        let current = track.isCurrent(in: model) && (track.isTelegram || playable == true)
        let label = current ? Text("Remove \(track.title) from Playlist") : Text("Remove from Playlist")
        let remove = { removeTrack(track.id, from: list) }
        return HStack(spacing: 4) {
            if !track.isTelegram, playable == nil {
                ProgressView("Checking track…")
                    .frame(maxWidth: .infinity, minHeight: 78)
            } else if editing {
                Button(role: .destructive, action: remove) {
                    Image(systemName: "minus.circle.fill").font(.title2)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(label).accessibilityHint("Removes only this entry.")
                .accessibilityIdentifier("playlist-remove-\(track.id.uuidString)")
                PlaylistSong(track: track, current: current)
                    .frame(minHeight: 68)
                    .accessibilityFocused($focused, equals: track.id)
                    .accessibilityIdentifier("playlist-track-\(track.id.uuidString)")
            } else {
                PlaylistCacheRow(track: track, current: current, playable: playable, focused: $focused,
                                 play: { play(list, track.id) }, openStorage: { showingStorage = true })
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            if !editing {
                Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive, action: remove)
                    .accessibilityLabel(label).accessibilityHint("Removes only this entry.")
            }
        }
    }

    private func removeTrack(_ trackID: UUID, from list: LocalPlaylist) {
        guard let index = list.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        let neighbor = list.tracks.dropFirst(index + 1).first?.id ?? list.tracks.prefix(index).last?.id
        write {
            try await model.localPlaylists.remove(trackID, from: id)
            focused = neighbor
        }
    }

    private func write(failure: LocalizedStringKey = "Couldn’t Save Playlist", _ operation: @escaping @MainActor () async throws -> Void) {
        guard !writing else { return }
        writing = true
        Task {
            defer { writing = false }
            do { try await operation() }
            catch { issue = PlaylistIssue(error, failure: failure) }
        }
    }
}

// MARK: - Shared playlist layout

enum PlaylistStyle {
    static let page = WharfColor.dynamic(light: 0xFFFFFF, dark: 0x000000)
    static let inset = WharfColor.dynamic(light: 0xF2F2F6, dark: 0x1C1C1E)
    static let secondary = Color(WharfColor.dynamicUIColor(light: 0x62646B, dark: 0xB1B2BB,
                                                           increasedLight: 0x48484A, increasedDark: 0xD1D1D6))
    static let accent = WharfColor.dynamic(light: 0x005AC1, dark: 0x78B5FF)
    static let fill = WharfColor.dynamic(light: 0x005AC1, dark: 0x115FC4)
    static let quiet = WharfColor.dynamic(light: 0xE9F1FE, dark: 0x172941)
    static let error = WharfColor.dynamic(light: 0xB22024, dark: 0xFF9285)
    static let rowInsets = EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)
}

private extension View {
    func playlistListStyle() -> some View {
        listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(PlaylistStyle.page)
    }
}

private struct PlaylistActionStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(primary ? Color.white : PlaylistStyle.accent)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(primary ? PlaylistStyle.fill : PlaylistStyle.quiet, in: Capsule())
            .contentShape(Capsule())
            .opacity(!enabled ? 0.5 : (configuration.isPressed ? 0.7 : 1))
    }
}

private struct PlaylistDraftPreview: View {
    let track: LocalPlaylistTrack
    var first = false
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let current = track.canStartPlaylistDraft(in: model)
        VStack(alignment: .leading, spacing: 8) {
            if first {
                Text("First Track").font(.headline).padding(.bottom, 2).accessibilityHidden(true)
            }
            PlaylistSong(track: track, current: current)
                .accessibilityLabel(current ? (first ? Text("First Track, \(track.title)") : Text(verbatim: track.title)) : Text("Unavailable"))
                .accessibilityIdentifier("playlist-first-track", isEnabled: first)
            if current { PlaylistCacheNote(track: track) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The editor and the saved row have the same sleeve and title dimensions.
/// A cache caption appears only on saved rows, inside the Play label; its
/// independent recovery control lives beside the button, never inside it.
struct PlaylistSong: View {
    let track: LocalPlaylistTrack
    let current: Bool
    var status: PlaylistSongStatus? = nil
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var playing: Bool?

    var body: some View {
        let playback = viewer.playback
        let large = textSize >= .xxLarge
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: large ? .top : .center, spacing: 12))
        layout {
            if current {
                PlaylistCover(track: track)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: track.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(playing == nil ? Color.primary : PlaylistStyle.accent)
                    if let artist = track.artist {
                        Text(verbatim: artist).font(.subheadline).foregroundStyle(PlaylistStyle.secondary)
                    }
                    if let status { status.caption }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                if let status, status.action == nil, !large {
                    if let playing {
                        Image(systemName: PlaybackIndicator.symbol(playing: playing))
                            .foregroundStyle(PlaylistStyle.accent)
                    } else if let time = MediaText.duration(track.duration) {
                        Text(verbatim: time).font(.footnote.monospacedDigit())
                            .foregroundStyle(PlaylistStyle.secondary).fixedSize()
                    }
                }
            } else {
                Label("Unavailable", systemImage: "music.note")
                    .foregroundStyle(PlaylistStyle.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            }
        }
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(current ? Text(verbatim: track.title) : Text("Unavailable"))
        .accessibilityValue(Text(verbatim: current ? spokenDetails : ""))
        .onReceive(playback.$phase.removeDuplicates().combineLatest(playback.$isPlaying.removeDuplicates())
            .receive(on: DispatchQueue.main)) { _ in
            guard current, status != nil else { playing = nil; return }
            playing = playback.playingPlaylistTrack?.hasSameSource(as: track) == true ? playback.isPlaying : nil
        }
    }

    private var spokenDetails: String {
        let source = track.isTelegram ? String(localized: "From Telegram") : model.deviceName
        let playback = playing.map { $0 ? String(localized: "Playing") : String(localized: "Paused") }
        return [track.artist, source, MediaText.spokenDuration(track.duration), playback, status?.spoken]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

/// No provider, tag or lyric reads. An in-place thumbnail fill is a new
/// rendering key even if the cache UUID and the saved track never changed.
private struct PlaylistCover: View {
    let track: LocalPlaylistTrack
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var artwork: (key: CoverKey, image: UIImage)?
    @State private var playerImage: ObjectIdentifier?

    private struct CoverKey: Equatable {
        let track: LocalPlaylistTrack
        let entryID: UUID?
        let thumbnail: Data?
        let playerImage: ObjectIdentifier?
    }

    private var coverKey: CoverKey? {
        guard phase == .active, track.isCurrent(in: model) else { return nil }
        let copy = track.cachedEntry(in: model)
        return CoverKey(track: track, entryID: copy?.id, thumbnail: copy?.musicInfo?.thumbnail,
                        playerImage: playerImage)
    }

    private var liveCover: UIImage? {
        let playback = viewer.playback
        guard playback.playingPlaylistTrack?.hasSameSource(as: track) == true,
              playback.cachedMusic?.matches(track.cachedEntry(in: model)) != false else { return nil }
        return playback.artwork
    }

    var body: some View {
        let key = coverKey
        let playback = viewer.playback
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        shape.fill(PlaylistStyle.inset)
            .frame(width: 52, height: 52)
            .overlay {
                if let artwork, artwork.key == key {
                    Image(uiImage: artwork.image).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note").font(.system(size: 17, weight: .medium))
                        .foregroundStyle(PlaylistStyle.secondary)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color(.separator), lineWidth: contrast == .increased ? 1 : 0.5))
            .accessibilityHidden(true)
            .task(id: key) {
                artwork = nil
                guard let key else { return }
                if let liveCover {
                    artwork = (key, liveCover)
                    return
                }
                let cover = await model.localPlaylists.cover(for: track, playback: playback)
                guard !Task.isCancelled, key == coverKey else { return }
                if let image = cover ?? key.thumbnail.flatMap({ UIImage(data: $0) }) {
                    artwork = (key, image)
                }
            }
            .onReceive(playback.$artwork.combineLatest(playback.$phase.removeDuplicates())
                .receive(on: DispatchQueue.main)) { _ in
                // Re-read the verified player after publication. Never apply the
                // publisher payload directly: Next may already have replaced it.
                if phase == .active, let liveCover { playerImage = ObjectIdentifier(liveCover) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramImagesCleared)) { _ in
                if track.isTelegram { artwork = nil }
            }
    }
}
