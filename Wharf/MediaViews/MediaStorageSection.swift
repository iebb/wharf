import SwiftUI

/// Settings → Storage: the on-device thumbnails and track details.
struct MediaStorageSection: View {
    @EnvironmentObject private var model: AppModel
    var cache: MediaDetailsCache = .shared
    /// Beside the label in the one-column sheet; under it when the card is narrow.
    var sizeBeside = true
    var footerInside = false
    @State private var size: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            settingsHeader("Storage")
            sizeRow
            settingsSeparator()
            Button {
                model.telegramCache.clearImages()
                let cache = cache
                Task {
                    await Task.detached(priority: .userInitiated) { cache.clear() }.value
                    await measure()
                }
            } label: {
                Text("Clear Thumbnails")
                    .font(.body)
                    .foregroundStyle(WharfColor.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("clear-thumbnails")
            if footerInside {
                Text("Wharf keeps thumbnails, artwork and track details from your files on this device so it doesn't have to read them again. Clearing them doesn't change your files.")
                    .font(.footnote)
                    .foregroundStyle(WharfColor.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
            }
        }
        .task { await measure() }
    }

    @ViewBuilder
    private var sizeRow: some View {
        let value = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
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

    private func measure() async {
        let cache = cache
        size = await Task.detached(priority: .utility) { cache.totalBytes }.value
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
