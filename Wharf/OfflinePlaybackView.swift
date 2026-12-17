import SwiftUI

/// Browse verified app-private playback snapshots without a provider location.
struct OfflinePlaybackView: View {
    static let symbol = "play.rectangle.on.rectangle"

    /// Use visible order to restore the next or previous item if the original goes away.
    struct ReturnAnchor: Equatable {
        let id: UUID
        let alternatives: [UUID]
    }

    private enum Focus: Hashable { case row(UUID), empty }
    private enum Issue: Equatable {
        case missing, openFailed
        var title: LocalizedStringKey {
            switch self {
            case .missing: "No Longer Cached"
            case .openFailed: "Couldn't Open File"
            }
        }
        var message: LocalizedStringKey {
            switch self {
            case .missing: "This item isn’t available offline. To play it offline again, reconnect and cache it from its original location."
            case .openFailed: "Try again."
            }
        }
    }

    let store: OfflinePlaybackStore
    let inlineTitle: Bool
    let playerPresented: Bool
    @Binding var playerReturn: ReturnAnchor?
    let open: (UUID) throws -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var artworkSide: CGFloat = 48
    @AccessibilityFocusState private var focus: Focus?
    @State private var removal: OfflinePlaybackEntry?
    @State private var issue: Issue?
    @State private var issueReturn: ReturnAnchor?
    @State private var removalReturn: ReturnAnchor?

    private var slotSide: CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return 56 }
        return inlineTitle ? artworkSide * 40 / 48 : artworkSide
    }

    private var pilotEntries: [OfflinePlaybackEntry] {
        store.entries.filter { !$0.scope.hasPrefix(PlayedMusicPolicy.scopePrefix) }
    }

    var body: some View {
        let sorted = pilotEntries.sorted(by: ordered)
        let music = sorted.filter { $0.mediaKind == .audio }
        let videos = sorted.filter { $0.mediaKind == .video }
        return ScrollViewReader { scroll in
            List {
                if store.loadFailed { loadError }
                mediaSection("Music", entries: music, other: videos)
                mediaSection("Videos", entries: videos, other: music)
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(14)
            .overlay {
                if sorted.isEmpty && !store.loadFailed { emptyState }
            }
            .task(id: playerPresented) {
                guard !playerPresented, let anchor = playerReturn else { return }
                await restore(anchor, scroll: scroll, scrollToRow: true)
                if !Task.isCancelled { playerReturn = nil }
            }
            .onChange(of: issue) { _, value in
                guard value == nil, let anchor = issueReturn else { return }
                issueReturn = nil
                Task { await restore(anchor, scroll: scroll, scrollToRow: false) }
            }
            .onChange(of: removal == nil) { _, dismissed in
                guard dismissed, let anchor = removalReturn else { return }
                removalReturn = nil
                Task { await restore(anchor, scroll: scroll, scrollToRow: false) }
            }
        }
        .navigationTitle("Offline Playback")
        .navigationBarTitleDisplayMode(inlineTitle ? .inline : .large)
        .accessibilityIdentifier("offline-playback-browser")
        .alert(Text("Remove “\(removal?.name ?? "")” from Cache?"), isPresented: confirmsRemoval, presenting: removal) { entry in
            Button("Remove from Cache", role: .destructive) {
                let group = entry.mediaKind
                let anchor = returnAnchor(entry.id, in: sorted.filter { $0.mediaKind == group }, other: sorted.filter { $0.mediaKind != group })
                store.remove(entry.id)
                removalReturn = anchor
            }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("This removes the temporary copy. The original and any downloaded copy stay where they are.")
        }
        .alert(issue?.title ?? "", isPresented: presentsIssue, presenting: issue) { _ in
            Button("OK", role: .cancel) { }
        } message: { issue in
            Text(issue.message)
        }
    }

    private var confirmsRemoval: Binding<Bool> {
        Binding(get: { removal != nil }, set: { if !$0 { removal = nil } })
    }

    private var presentsIssue: Binding<Bool> {
        Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })
    }

    private func displayTitle(_ entry: OfflinePlaybackEntry) -> String {
        guard entry.mediaKind == .audio else { return entry.name }
        let stem = (entry.name as NSString).deletingPathExtension
        return stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? entry.name : stem
    }

    private func ordered(_ lhs: OfflinePlaybackEntry, _ rhs: OfflinePlaybackEntry) -> Bool {
        let titleOrder = displayTitle(lhs).localizedStandardCompare(displayTitle(rhs))
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        if !lhs.name.utf8.elementsEqual(rhs.name.utf8) { return lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8) }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    @ViewBuilder
    private func mediaSection(_ title: LocalizedStringKey, entries: [OfflinePlaybackEntry], other: [OfflinePlaybackEntry]) -> some View {
        if !entries.isEmpty {
            Section {
                ForEach(entries, id: \.id) { entry in
                    Button {
                        let anchor = returnAnchor(entry.id, in: entries, other: other)
                        do {
                            try open(entry.id)
                            playerReturn = anchor
                        } catch {
                            store.reconcile()
                            issueReturn = anchor
                            issue = !store.loadFailed && !store.entries.contains(where: { $0.id == entry.id }) ? .missing : .openFailed
                        }
                    } label: {
                        row(entry)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: entry.name))
                    .accessibilityFocused($focus, equals: .row(entry.id))
                    .contextMenu {
                        Button("Remove from Cache", systemImage: "trash", role: .destructive) { removal = entry }
                    }
                    .accessibilityAction(named: Text("Remove from Cache")) { removal = entry }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(WharfColor.card)
                    .alignmentGuide(.listRowSeparatorLeading) { [slotSide] in $0[.leading] + slotSide + 12 }
                }
            } header: {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(WharfColor.mutedForeground)
                    .textCase(nil)
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    private func row(_ entry: OfflinePlaybackEntry) -> some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return HStack(alignment: large ? .top : .center, spacing: 12) {
            Image(systemName: entry.mediaKind == .audio ? "music.note" : "film")
                .font(.title3)
                .foregroundStyle(WharfColor.mutedForeground)
                .frame(width: slotSide, height: slotSide)
                .background(Color(.tertiarySystemFill), in: shape)
                .imageEdge(shape)
                .accessibilityHidden(true)
            Text(verbatim: displayTitle(entry))
                .font(.body)
                .foregroundStyle(.primary)
                .lineLimit(large ? nil : 1)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 64)
        .contentShape(Rectangle())
    }

    private var emptyState: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 8) {
                    Image(systemName: Self.symbol)
                        .font(.system(size: 44))
                        .foregroundStyle(WharfColor.accent)
                        .accessibilityHidden(true)
                    Text(store.limitBytes == 0 ? "Playback Cache Is Off" : "Nothing Cached Yet")
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($focus, equals: .empty)
                    Text(store.limitBytes == 0
                         ? "Set a Playback Cache Limit in Settings to cache music and videos."
                         : "Choose Cache for Offline Playback on a song or video to play it without internet access.")
                        .font(.subheadline)
                        .foregroundStyle(WharfColor.mutedForeground)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
    }

    private var loadError: some View {
        ContentUnavailableView {
            Label("Couldn't Load Files", systemImage: "exclamationmark.triangle")
        } actions: {
            Button("Try Again") { store.reconcile() }
                .buttonStyle(.wharfPrimaryInline)
        }
    }

    private func returnAnchor(_ id: UUID, in entries: [OfflinePlaybackEntry], other: [OfflinePlaybackEntry]) -> ReturnAnchor {
        let ids = entries.map(\.id)
        guard let index = ids.firstIndex(of: id) else { return ReturnAnchor(id: id, alternatives: other.map(\.id)) }
        let alternatives = Array(ids.dropFirst(index + 1)) + Array(ids.prefix(index).reversed()) + other.map(\.id)
        return ReturnAnchor(id: id, alternatives: alternatives)
    }

    private func restore(_ anchor: ReturnAnchor, scroll: ScrollViewProxy, scrollToRow: Bool) async {
        await Task.yield()
        guard !Task.isCancelled else { return }
        let surviving = Set(pilotEntries.map(\.id))
        let id = ([anchor.id] + anchor.alternatives).first(where: surviving.contains)
            ?? pilotEntries.sorted(by: ordered).first?.id
        if let id {
            if scrollToRow { scroll.scrollTo(id) }
            await Task.yield()
            if !Task.isCancelled { focus = .row(id) }
        } else if !store.loadFailed {
            focus = .empty
        }
    }
}
