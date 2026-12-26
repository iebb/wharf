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
            .tint(WharfColor.accent)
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
                committed = false
                saved = nil
                expired = false
            }) { choice in
                NavigationStack {
                    if let track = choice.track, track.isCurrent(in: model) {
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
            .onChange(of: receipt?.id) { _, _ in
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
                if id != nil { notice = nil }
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
            ProgressView().opacity(showProgress ? 1 : 0)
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
        if creating || destination == .create || model.localPlaylists.playlists.isEmpty {
            PlaylistNameEditor(track: track, saved: saved)
        } else {
            List {
                Text("Add to Local Playlist")
                    .font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .listRowSeparator(.hidden)
                VStack(alignment: .leading, spacing: 0) {
                    PlaylistSong(track: track)
                    PlaylistCacheNote(track: track)
                }
                .listRowSeparator(.hidden)
                Button("Create a Local Playlist", systemImage: "plus") { creating = true }
                    .frame(minHeight: 44)
                    .accessibilityHint("Starts a playlist with \(track.title).")
                    .accessibilityIdentifier("playlist-create")
                ForEach(model.localPlaylists.playlists) { playlist in
                    destinationRow(playlist)
                }
            }
            .listStyle(.plain)
            .disabled(adding != nil)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }.disabled(adding != nil)
                        .accessibilityIdentifier("playlist-cancel")
                }
            }
            .interactiveDismissDisabled(adding != nil)
            .playlistIssue($issue)
        }
    }

    @ViewBuilder private func destinationRow(_ playlist: LocalPlaylist) -> some View {
        if playlist.tracks.contains(where: { $0.hasSameSource(as: track) }) {
            HStack {
                PlaylistLabel(playlist: playlist, alreadyAdded: true)
                Image(systemName: "checkmark").foregroundStyle(WharfColor.accent)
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
                    else { Image(systemName: "plus").foregroundStyle(WharfColor.accent) }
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(renaming == nil ? LocalizedStringKey("Create a Local Playlist") : "Rename Playlist")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                if let track {
                    let current = track.isCurrent(in: model)
                    let source = track.isTelegram ? String(localized: "From Telegram") : model.deviceName
                    let details = [track.artist, source].compactMap { $0 }.joined(separator: ", ")
                    VStack(alignment: .leading, spacing: 0) {
                        Text("First Track").font(.footnote.weight(.medium)).foregroundStyle(WharfColor.mutedForeground)
                            .accessibilityHidden(true)
                        PlaylistSong(track: track)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(current ? Text("First Track, \(track.title)") : Text("Unavailable"))
                            .accessibilityValue(Text(verbatim: current ? details : ""))
                            .accessibilityIdentifier("playlist-first-track")
                        PlaylistCacheNote(track: track)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Playlist Name").font(.footnote.weight(.medium)).accessibilityHidden(true)
                    TextField("Playlist Name", text: $name, selection: $selection)
                        .focused($focused).autocorrectionDisabled()
                        .submitLabel(.done).onSubmit(submit)
                        .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 48)
                        .background(WharfColor.dynamic(light: 0xF2F2F7, dark: 0x303034), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("playlist-name")
                        .onChange(of: name) { validation = nil }
                        .allowsHitTesting(!saving)
                    if let validation {
                        Text(verbatim: validation).font(.footnote).foregroundStyle(WharfColor.error)
                    }
                    if renaming == nil && track == nil {
                        Text("The playlist stays on this device.")
                            .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    }
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                    .accessibilityIdentifier("playlist-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView() }
                else {
                    Button("Save", action: submit).disabled(trimmed.isEmpty)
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
        guard value.count <= 80 else { reject(String(localized: "Use 80 characters or fewer.")); return }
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
    struct Session: Identifiable { let id = UUID() }
    var session: Session?
    var startingPlayback = false
}

struct LocalPlaylistSection: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var phase
    @Binding var presentation: PlaylistLibraryPresentation
    let focused: AccessibilityFocusState<Bool>.Binding

    private var count: Int? {
        let store = model.localPlaylists
        return store.isRestoring || store.loadFailed || phase != .active ? nil : store.playlists.count
    }

    var body: some View {
        Button {
            guard presentation.session == nil, !presentation.startingPlayback else { return }
            presentation.session = .init()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "music.note.list").font(.title3).frame(width: 24)
                Text("Playlists").font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if presentation.startingPlayback { ProgressView() }
                else {
                    if let count {
                        Text(count, format: .number).font(.subheadline.monospacedDigit())
                            .foregroundStyle(WharfColor.mutedForeground).privacySensitive()
                    }
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .foregroundStyle(WharfColor.accent)
            .padding(.vertical, 6).frame(minHeight: 55).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .listRowSeparator(.visible, edges: .all)
        .disabled(presentation.startingPlayback)
        .accessibilityLabel("Playlists")
        .accessibilityValue(count.map { $0 == 1 ? Text("1 playlist") : Text("\($0) playlists") } ?? Text(""))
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
            PlaylistIndex { playlist, trackID in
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

private struct PlaylistLabel: View {
    let playlist: LocalPlaylist
    var alreadyAdded = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note.list").font(.title3).foregroundStyle(WharfColor.accent)
                .frame(width: 44, height: 44)
                .background(WharfColor.dynamic(light: 0xE9F1FB, dark: 0x23354A), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: playlist.name).font(.body.weight(.semibold)).foregroundStyle(Color.primary)
                Text(verbatim: playlist.trackCount)
                if alreadyAdded { Text("Already Added") }
            }
            .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .multilineTextAlignment(.leading).frame(minHeight: 64)
    }
}

private struct PlaylistIndex: View {
    @State private var selected: UUID?
    let play: (LocalPlaylist, UUID?) -> Void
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
        .listStyle(.plain)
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

private struct PlaylistDetail: View {
    let id: UUID
    let goBack: () -> Void
    let goToMusic: () -> Void
    let play: (LocalPlaylist, UUID?) -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var phase
    @State private var editing = false
    @State private var renaming = false
    @State private var showingStorage = false
    @State private var deleting = false
    @State private var writing = false
    @State private var issue: PlaylistIssue?
    @State private var available: Set<UUID>?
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
            List {
                header(playlist)
                    .environment(\.editMode, .constant(.inactive))
                    .listRowSeparator(.hidden)
                ForEach(playlist.tracks) { track in
                    trackRow(track, in: playlist)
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
            .listStyle(.plain)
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
                available = nil
                permissionRevision &+= 1
            }
            .task(id: check) {
                // Recheck on each return, even if browsing changed only the in-memory peer cache.
                available = nil
                guard let check else { return }
                let result = await model.localPlaylists.availability(in: check.playlist)
                if !Task.isCancelled { available = result }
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

    private func header(_ list: LocalPlaylist) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: list.name).font(.title.bold()).foregroundStyle(Color.primary)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("playlist-title")
                Text(verbatim: list.trackCount)
                if list.tracks.contains(where: { $0.isTelegram && $0.isCurrent(in: model) && $0.cachedEntry(in: model) == nil }) {
                    Text("Some tracks may need an internet connection.")
                }
            }
            .font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
            if list.tracks.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "music.note").font(.system(size: 48))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("No Tracks").font(.title2.bold())
                    guidance.foregroundStyle(WharfColor.mutedForeground)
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
                    .font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        playButton(list).fixedSize()
                        musicButton.wharfSecondaryButton().fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        playButton(list)
                        musicButton.wharfSecondaryButton()
                    }
                }
                guidance.font(.footnote).foregroundStyle(WharfColor.mutedForeground)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 8)
    }

    private var musicButton: some View {
        Button("Go to Music", action: goToMusic)
            .accessibilityIdentifier("playlist-go-to-music")
            .accessibilityFocused($goFocused)
    }

    private func playButton(_ list: LocalPlaylist) -> some View {
        let first = list.tracks.first
        return Button("Play All", systemImage: "play.fill") { play(list, nil) }
            .labelStyle(.titleAndIcon)
            .buttonStyle(WharfPrimaryButtonStyle(width: .intrinsic, minHeight: 46))
            .disabled(first.map { available?.contains($0.id) != true || !$0.isCurrent(in: model) } ?? true)
            .accessibilityHint("Plays this playlist in order.")
            .accessibilityIdentifier("playlist-play-all")
    }

    private func trackRow(_ track: LocalPlaylistTrack, in list: LocalPlaylist) -> some View {
        let current = track.isCurrent(in: model)
        let unavailable = !current || available?.contains(track.id) == false
        let label = current ? Text("Remove \(track.title) from Playlist") : Text("Remove from Playlist")
        let remove = { removeTrack(track.id, from: list) }
        let offlineMiss = unavailable && current && track.isTelegram && model.offline
        let song = PlaylistSong(track: track, editing: editing, unavailable: unavailable && !offlineMiss, indicatesPlayback: true)
        return HStack(spacing: 4) {
            if editing {
                Button(role: .destructive, action: remove) {
                    Image(systemName: "minus.circle.fill").font(.title2)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(label).accessibilityHint("Removes only this entry.")
                .accessibilityIdentifier("playlist-remove-\(track.id.uuidString)")
                song.accessibilityFocused($focused, equals: track.id)
                    .accessibilityIdentifier("playlist-track-\(track.id.uuidString)")
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Button { play(list, track.id) } label: { song }
                        .buttonStyle(.plain)
                        .disabled(unavailable || available == nil)
                        .accessibilityLabel(current ? Text("Play \(track.title)") : Text("Unavailable"))
                        .accessibilityHint(unavailable ? Text("") : Text("Plays from this track in playlist order."))
                        .accessibilityIdentifier("playlist-track-\(track.id.uuidString)")
                        .accessibilityFocused($focused, equals: track.id)
                    // Keep the guidance readable independently of the disabled Play button.
                    if unavailable && track.needsSourceChat(in: model) {
                        Text("Open the source chat in Wharf, then return here.")
                            .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 8)
                            .accessibilityIdentifier("playlist-open-source-chat-\(track.id.uuidString)")
                    } else if current && (available?.contains(track.id) == true || offlineMiss) {
                        PlaylistCacheRow(track: track) { showingStorage = true }
                    }
                }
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

/// Only the verified display snapshot and an existing cover are used. Neither
/// showing a row nor focusing it should open a song or request new artwork.
private struct PlaylistSong: View {
    let track: LocalPlaylistTrack
    var editing = false
    var unavailable = false
    var indicatesPlayback = false
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.scenePhase) private var phase
    @State private var artwork: (key: CoverKey, image: UIImage)?
    @State private var playing: Bool?

    private struct CoverKey: Equatable {
        let track: LocalPlaylistTrack
        let entryID: UUID?
        let thumbnail: Data?
    }

    private var coverKey: CoverKey? {
        guard phase == .active, track.isCurrent(in: model) else { return nil }
        let copy = track.cachedEntry(in: model)
        return CoverKey(track: track, entryID: copy?.id, thumbnail: copy?.musicInfo?.thumbnail)
    }

    var body: some View {
        let playback = viewer.playback
        let key = coverKey
        let image = artwork?.key == key ? artwork?.image : nil
        let current = track.isCurrent(in: model)
        let source = track.isTelegram ? String(localized: "From Telegram") : model.deviceName
        let duration = editing ? nil : track.duration
        let details = [track.artist, source, MediaText.spokenDuration(duration),
                       unavailable ? String(localized: "Unavailable") : nil].compactMap { $0 }.joined(separator: ", ")
        Group {
            if current {
                TrackRow(filename: track.title,
                         details: MediaDetails(duration: duration, title: track.title, artist: track.artist),
                         active: nil, telegram: nil, artwork: image, grouped: false, columns: false, albumArtist: nil,
                         hasLinkedLyrics: false, nowPlaying: !editing && playing != nil, playing: playing == true,
                         buffering: false, selecting: false, selected: false,
                         playlistSource: source, playlistUnavailable: unavailable)
                    .accessibilityLabel(Text(verbatim: track.title))
                    .accessibilityValue(Text(verbatim: details))
            } else {
                Label("Unavailable", systemImage: "music.note").foregroundStyle(WharfColor.mutedForeground)
                    .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
            }
        }
        .task(id: key) {
            artwork = nil
            guard let key else { return }
            let cover = await model.localPlaylists.cover(for: track, playback: playback)
            guard !Task.isCancelled, key == coverKey else { return }
            if let image = cover ?? key.thumbnail.flatMap({ UIImage(data: $0) }) {
                artwork = (key, image)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramImagesCleared)) { _ in
            if track.isTelegram { artwork = nil }
        }
        .onReceive(playback.$phase.removeDuplicates().combineLatest(playback.$isPlaying.removeDuplicates())
            .receive(on: DispatchQueue.main)) { _ in
            guard indicatesPlayback else { return }
            playing = playback.playingPlaylistTrack?.hasSameSource(as: track) == true ? playback.isPlaying : nil
        }
    }
}
