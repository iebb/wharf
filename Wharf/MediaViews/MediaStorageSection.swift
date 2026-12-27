import SwiftUI

/// The clear belongs to the cache, not the current Settings layout or sheet lifetime.
@MainActor @Observable
final class MediaStorageState {
    static let shared = MediaStorageState(cache: .shared)

    private let cache: MediaDetailsCache
    private let readSize: @MainActor (MediaDetailsCache) async -> Int64
    private var measurement: UUID?
    private(set) var size: Int64?
    private(set) var isClearing = false

    init(cache: MediaDetailsCache, readSize: @escaping @MainActor (MediaDetailsCache) async -> Int64 = { cache in
        await Task.detached(priority: .utility) { cache.totalBytes }.value
    }) {
        self.cache = cache
        self.readSize = readSize
    }

    func refresh() async {
        guard !isClearing else { return }
        let request = UUID()
        measurement = request
        let bytes = await readSize(cache)
        guard !Task.isCancelled, measurement == request else { return }
        size = bytes
    }

    @discardableResult
    func clear(clearImages: () -> Void) -> Task<Void, Never>? {
        guard !isClearing else { return nil }
        isClearing = true
        measurement = nil // An earlier size read must not overwrite the post-clear result.
        clearImages()
        return Task { [cache] in
            await Task.detached(priority: .userInitiated) { cache.clear() }.value
            size = await readSize(cache)
            isClearing = false
        }
    }
}

/// Settings → Storage: the on-device thumbnails and track details.
struct MediaStorageSection: View {
    @EnvironmentObject private var model: AppModel
    var storage: MediaStorageState = .shared
    /// Beside the label in the one-column sheet; under it when the card is narrow.
    var sizeBeside = true
    var footerInside = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            settingsHeader("Storage")
            sizeRow
            settingsSeparator()
            Button {
                storage.clear { model.telegramCache.clearImages() }
            } label: {
                HStack {
                    if storage.isClearing {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text("Clearing Thumbnails…")
                    } else {
                        Text("Clear Thumbnails")
                    }
                }
                .font(.body)
                .foregroundStyle(storage.isClearing ? WharfColor.mutedForeground : WharfColor.accent)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(storage.isClearing)
            .accessibilityIdentifier("clear-thumbnails")
            if footerInside {
                Self.footer
                    .padding(.top, 12)
                    .padding(.bottom, 16)
            }
        }
        .task { await storage.refresh() }
    }

    static var footer: some View {
        Text("This clears cached thumbnails, artwork and track details on this device, including Telegram thumbnails and covers. Your files and offline copies aren’t affected.")
            .font(.footnote)
            .foregroundStyle(WharfColor.mutedForeground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var sizeRow: some View {
        let value = storage.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
        if sizeBeside {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Thumbnails and Track Details").font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(verbatim: value).font(.body).foregroundStyle(SettingsColor.value)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text("Thumbnails and Track Details").font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: value).font(.body).foregroundStyle(SettingsColor.value)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}

enum SettingsColor {
    /// Header and value text: the app's secondary text colour.
    static var value: Color { WharfColor.mutedForeground }
}

func settingsHeader(_ title: LocalizedStringKey) -> some View {
    Text(title)
        .font(.headline.weight(.semibold))
        .foregroundStyle(SettingsColor.value)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .accessibilityAddTraits(.isHeader)
}

func settingsSeparator() -> some View {
    Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 0.5).padding(.leading, 16)
}
