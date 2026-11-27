import SwiftUI
import WharfTelegram

/// A tab of the Telegram root (build 5 §2): All Chats, or one of the
/// account's own chat folders.
enum TelegramTab: Hashable {
    case all
    case folder(Int32)

    /// Stored as `"all"` or the folder ID.
    var storage: String {
        switch self {
        case .all: "all"
        case .folder(let id): String(id)
        }
    }

    init(storage: String?) {
        if let storage, let id = Int32(storage) { self = .folder(id) } else { self = .all }
    }
}

/// Folder tab rules, without views.
enum TelegramFolderTabs {
    static func key(_ connection: UUID) -> String { "telegram.folderTab." + connection.uuidString }

    /// The remembered tab when its folder still exists; All Chats otherwise.
    static func resolve(stored: String?, folders: [TelegramDialogFilter]) -> TelegramTab {
        let tab = TelegramTab(storage: stored)
        guard case .folder(let id) = tab, folders.contains(where: { $0.id == id }) else { return .all }
        return tab
    }

    /// No folders, not loaded yet, or failed: no row at all.
    static func showsRow(_ folders: [TelegramDialogFilter]) -> Bool { !folders.isEmpty }

    /// A custom folder is already in Telegram order (including its pins).
    static func order(_ rows: [TelegramRow], tab: TelegramTab, byName: Bool) -> [TelegramRow] {
        tab == .all ? TelegramOrdering.root(rows, byName: byName) : rows
    }

    /// Search Chats matches names within the selected tab's chats only.
    static func search(_ rows: [TelegramRow], query: String) -> [TelegramRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rows }
        return rows.filter { $0.item.name.localizedStandardContains(trimmed) }
    }
}

enum TelegramFolderRefresh {
    case loaded([TelegramDialogFilter])
    case unavailable

    var folders: [TelegramDialogFilter] {
        switch self {
        case .loaded(let folders): folders
        case .unavailable: []
        }
    }

    /// Definitions can stay unchanged while category membership changes.
    func shouldReload(_ folder: TelegramDialogFilter, previous: TelegramDialogFilter?, periodic: Bool) -> Bool {
        folder != previous || (periodic && !folder.isShared && !folder.categories.isEmpty)
    }
}

/// The last successful folder list, owned by a specific Telegram account.
/// Removed on refresh failure, sign-out, or reconnect.
enum TelegramFolderStore {
    struct Snapshot: Codable, Equatable {
        let account: String
        let folders: [TelegramDialogFilter]
    }

    private static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("TelegramFolders", isDirectory: true)
    }
    private static func file(_ connection: UUID) -> URL { directory.appendingPathComponent(connection.uuidString + ".json") }

    static func load(_ connection: UUID, account: String) -> [TelegramDialogFilter]? {
        guard let data = try? Data(contentsOf: file(connection)) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data), snapshot.account == account else {
            // Legacy snapshots were keyed only by connection; do not reuse them.
            remove(connection)
            return nil
        }
        return snapshot.folders
    }

    static func save(_ folders: [TelegramDialogFilter], connection: UUID, account: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(Snapshot(account: account, folders: folders)) else { return }
        try? data.write(to: file(connection), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func remove(_ connection: UUID) { try? FileManager.default.removeItem(at: file(connection)) }
}

/// All Chats and the account's folders, pinned under the navigation bar.
/// Read-only: no menu, reorder, add or edit.
struct TelegramFolderTabBar: View {
    let folders: [TelegramDialogFilter]
    let selection: TelegramTab
    let select: (TelegramTab) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var labelHeight: CGFloat = 18

    private var capsuleHeight: CGFloat { max(32, ceil(labelHeight) + 8) }
    private var stripHeight: CGFloat { capsuleHeight + 12 }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    capsule(.all, title: String(localized: "All Chats"))
                    ForEach(folders) { folder in capsule(.folder(folder.id), title: folder.title) }
                }
                .padding(.horizontal, 20)
            }
            // Pin the horizontal scroller's cross-axis size to the scaled
            // labels and keep automatic scroll material off the pills.
            .frame(height: stripHeight)
            .scrollEdgeEffectHidden(true, for: .all)
            .clipped()
            .onAppear { proxy.scrollTo(selection, anchor: .center) }
            .onChange(of: folders) { proxy.scrollTo(selection, anchor: .center) }
            .onChange(of: selection) { _, value in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { proxy.scrollTo(value, anchor: .center) }
            }
        }
        .frame(height: stripHeight)
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Telegram Folders"))
        .accessibilityIdentifier("telegram-tabs")
    }

    private func capsule(_ tab: TelegramTab, title: String) -> some View {
        let on = tab == selection
        return Button { select(tab) } label: {
            Text(verbatim: title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(on ? Color.white : Color.primary)
                .frame(maxWidth: 172)
                .padding(.horizontal, 14)
                .frame(height: capsuleHeight)
                .background(on ? WharfColor.primaryAction : Color(.tertiarySystemFill), in: Capsule())
                .frame(height: stripHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(tab)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .accessibilityIdentifier("telegram-tab-" + tab.storage)
    }
}
