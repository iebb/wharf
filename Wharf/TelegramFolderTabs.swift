import SwiftUI
import UIKit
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
/// Use the native UIKit scroller: on iOS 27 the SwiftUI horizontal scroller
/// in this header can reserve space and handle input without painting pills.
struct TelegramFolderTabBar: View {
    let folders: [TelegramDialogFilter]
    let selection: TelegramTab
    let select: (TelegramTab) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var labelSize: CGFloat = 15

    var body: some View {
        let font = UIFont.systemFont(ofSize: labelSize, weight: .medium)
        let capsuleHeight = max(32, ceil(font.lineHeight) + 8)
        TelegramFolderTabStrip(
            entries: [.init(tab: .all, title: String(localized: "All Chats"))]
                + folders.map { .init(tab: .folder($0.id), title: $0.title) },
            selection: selection, font: font, capsuleHeight: capsuleHeight,
            dark: colorScheme == .dark, accessibilitySize: dynamicTypeSize.isAccessibilitySize,
            reduceMotion: reduceMotion, select: select
        )
        .frame(height: capsuleHeight + 12)
    }
}

private struct TelegramFolderTabStrip: UIViewRepresentable {
    struct Entry: Equatable {
        let tab: TelegramTab
        let title: String
    }

    let entries: [Entry]
    let selection: TelegramTab
    let font: UIFont
    let capsuleHeight: CGFloat
    let dark: Bool
    let accessibilitySize: Bool
    let reduceMotion: Bool
    let select: (TelegramTab) -> Void

    func makeUIView(context: Context) -> Strip { Strip() }

    func updateUIView(_ view: Strip, context: Context) {
        view.select = select
        view.overrideUserInterfaceStyle = dark ? .dark : .light
        view.update(entries, selection: selection, font: font, height: capsuleHeight,
                    accessibilitySize: accessibilitySize, animated: !reduceMotion)
    }

    final class Strip: UIScrollView {
        private let row = UIStackView()
        private var entries: [Entry] = []
        private var buttons: [Pill] = []
        private var widths: [NSLayoutConstraint] = []
        private var naturalWidths: [CGFloat] = []
        private var accessibilitySize = false
        private var selection: TelegramTab = .all
        private var font = UIFont.systemFont(ofSize: 15, weight: .medium)
        private var height: CGFloat = 32
        private var centerOnLayout = false
        private var animateCenter = false
        private var lastWidth: CGFloat = 0
        var select: ((TelegramTab) -> Void)?

        init() {
            super.init(frame: .zero)
            backgroundColor = .systemBackground
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            alwaysBounceHorizontal = false
            clipsToBounds = true
            accessibilityIdentifier = "telegram-tabs"
            accessibilityLabel = String(localized: "Telegram Folders")
            accessibilityContainerType = .semanticGroup
            row.axis = .horizontal
            row.spacing = 8
            addSubview(row)
            row.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor, constant: 20),
                row.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor, constant: -20),
                row.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor),
                row.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor),
                row.heightAnchor.constraint(equalTo: frameLayoutGuide.heightAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(_ fresh: [Entry], selection: TelegramTab, font: UIFont, height: CGFloat,
                    accessibilitySize: Bool, animated: Bool) {
            let first = entries.isEmpty
            let selectedChanged = self.selection != selection
            let rebuild = entries != fresh || self.font != font || self.height != height
            let sizingChanged = self.accessibilitySize != accessibilitySize
            guard rebuild || selectedChanged || sizingChanged else { return }
            self.selection = selection
            self.accessibilitySize = accessibilitySize
            if rebuild {
                entries = fresh
                self.font = font
                self.height = height
                NSLayoutConstraint.deactivate(widths)
                widths.removeAll()
                naturalWidths.removeAll()
                for button in buttons { row.removeArrangedSubview(button); button.removeFromSuperview() }
                buttons = fresh.map { entry in
                    let button = Pill(title: entry.title, font: font, height: height)
                    button.accessibilityIdentifier = "telegram-tab-" + entry.tab.storage
                    button.addAction(UIAction { [weak self] _ in self?.select?(entry.tab) }, for: .touchUpInside)
                    row.addArrangedSubview(button)
                    let width = (entry.title as NSString).size(withAttributes: [.font: font]).width
                    naturalWidths.append(ceil(width) + 28)
                    widths.append(button.widthAnchor.constraint(equalToConstant: 0))
                    return button
                }
                updateWidths()
                NSLayoutConstraint.activate(widths)
            } else if sizingChanged {
                updateWidths()
            }
            for (entry, button) in zip(entries, buttons) { button.highlightSelection(entry.tab == selection) }
            centerOnLayout = true
            animateCenter = !first && selectedChanged && animated
            setNeedsLayout()
        }

        private func updateWidths() {
            // Accessibility pills may use the pane's full padded width so
            // the text doesn't shrink. Standard pills still cap at 200 pt.
            let maximum: CGFloat = accessibilitySize && bounds.width > 40 ? bounds.width - 40 : 200
            for (constraint, natural) in zip(widths, naturalWidths) { constraint.constant = min(maximum, natural) }
        }

        override func layoutSubviews() {
            let widthChanged = lastWidth != bounds.width
            lastWidth = bounds.width
            if widthChanged { updateWidths() }
            super.layoutSubviews()
            guard bounds.width > 0, centerOnLayout || widthChanged,
                  let index = entries.firstIndex(where: { $0.tab == selection }) else { return }
            let widths = widths.map(\.constant)
            let contentWidth = 40 + widths.reduce(0, +) + row.spacing * CGFloat(max(0, widths.count - 1))
            // UIKit can lay out the strip before the content guide has its
            // final width. Do not consume the initial restore in that pass.
            guard contentSize.width + 1 >= contentWidth else {
                centerOnLayout = true
                return
            }
            centerOnLayout = false
            let preceding = widths.prefix(index).reduce(0, +) + row.spacing * CGFloat(index)
            let center = 20 + preceding + widths[index] / 2
            let target = min(max(0, center - bounds.width / 2), max(0, contentWidth - bounds.width))
            setContentOffset(CGPoint(x: target, y: 0), animated: animateCenter && !widthChanged)
            animateCenter = false
        }
    }

    final class Pill: UIButton {
        private let capsule = UIView()
        private let capsuleHeight: CGFloat

        init(title: String, font: UIFont, height: CGFloat) {
            capsuleHeight = height
            super.init(frame: .zero)
            setTitle(title, for: .normal)
            titleLabel?.font = font
            titleLabel?.lineBreakMode = .byTruncatingTail
            titleLabel?.numberOfLines = 1
            var configuration = UIButton.Configuration.plain()
            configuration.title = title
            configuration.titleLineBreakMode = .byTruncatingTail
            configuration.contentInsets = .init(top: 0, leading: 14, bottom: 0, trailing: 14)
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = font
                return attributes
            }
            self.configuration = configuration
            capsule.isUserInteractionEnabled = false
            insertSubview(capsule, at: 0)
            accessibilityLabel = title
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            capsule.frame = CGRect(x: 0, y: (bounds.height - capsuleHeight) / 2, width: bounds.width, height: capsuleHeight)
            capsule.layer.cornerRadius = capsuleHeight / 2
        }

        func highlightSelection(_ on: Bool) {
            accessibilityTraits = on ? [.button, .selected] : [.button]
            capsule.backgroundColor = on ? UIColor(WharfColor.primaryAction) : .tertiarySystemFill
            configuration?.baseForegroundColor = on ? .white : .label
        }
    }
}
