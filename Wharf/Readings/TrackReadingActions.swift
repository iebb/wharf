import SwiftUI

private struct ReadingConsent: Identifiable { let id: UUID }

private extension EnvironmentValues {
    @Entry var readingConsent: Binding<ReadingConsent?>? = nil
}

/// Present outside Menu's transient content. Each surface owns its own sheet:
/// Lyrics may still be mounted under a full-screen Karaoke presentation.
private struct ReadingPresentation: ViewModifier {
    let readings: TrackReadings
    @State private var consent: ReadingConsent?

    func body(content: Content) -> some View {
        content
            .environment(\.readingConsent, $consent)
            .onChange(of: readings.selection) { _, _ in consent = nil }
            .task(id: readings.selection) {
                let model = JapaneseReaderModel.shared
                if readings.selection != nil, model.checking { await model.refresh() }
            }
            .sheet(item: $consent) { request in
                JapaneseReaderConsent(forSong: true) {
                    readings.suggest(for: request.id, allowDownload: true)
                }
            }
    }
}

extension View {
    @MainActor func trackReadingPresentation(readings: TrackReadings) -> some View {
        modifier(ReadingPresentation(readings: readings))
    }
}

/// Use the existing options menu when one is already present.
struct TrackReadingActions: View {
    let readings: TrackReadings
    var isAvailable: Bool { readings.selection != nil && JapaneseReaderModel.shared.isAvailable }

    var body: some View {
        if isAvailable {
            Menu {
                TrackReadingMenuItems(readings: readings)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .accessibilityIdentifier("nowPlaying.lyrics.options")
            .accessibilityLabel("Lyrics Options")
            .trackReadingPresentation(readings: readings)
        }
    }
}

struct TrackReadingMenuItems: View {
    let readings: TrackReadings
    private let inline: Bool
    @ObservedObject private var model = JapaneseReaderModel.shared
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.readingConsent) private var consent

    init(readings: TrackReadings, inline: Bool = false) {
        self.readings = readings
        self.inline = inline
    }

    var body: some View {
        if let id = readings.selection, model.isAvailable {
            if inline {
                status(for: id)
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Section("Japanese Readings") { actions(for: id) }
            }
        }
    }

    /// A failed local check isn't proof that the package is missing. Retry
    /// verification locally; only a confirmed sheet can authorize a download.
    private func request(_ id: UUID) {
        guard id == readings.selection, model.isAvailable, !model.busy, !model.checking else { return }
        if model.installed || model.failure == .check {
            readings.suggest(for: id)
        } else {
            consent?.wrappedValue = ReadingConsent(id: id)
        }
    }

    private var progress: LocalizedStringKey? {
        switch readings.phase {
        case .suggesting: "Suggesting readings…"
        case .preparing:
            switch model.phase {
            case .idle: "Checking model…"
            case .downloading: "Downloading model…"
            case .installing: "Installing model…"
            case .removing: "Removing model…"
            }
        default: nil
        }
    }

    @ViewBuilder private func actions(for id: UUID) -> some View {
        switch readings.phase {
        case .idle:
            Button("Suggest Readings", systemImage: "character.book.closed") { request(id) }
                .disabled(model.busy || model.checking)
                .accessibilityIdentifier("japanese-readings-suggest")
        case .shown:
            Button("Hide Suggested Readings", systemImage: "eye.slash") { readings.setVisible(false, for: id) }
                .accessibilityHint("Restores the original parentheses. Readings marked with ルビ stay above the kanji.")
        case .hidden:
            Button("Show Suggested Readings", systemImage: "eye") { readings.setVisible(true, for: id) }
        case .preparing, .suggesting:
            if let progress { Text(progress) }
            Button("Cancel", systemImage: "xmark.circle") { cancel(id) }
                .accessibilityLabel("Cancel Japanese Readings")
        case .failed:
            Text("Couldn’t Suggest Readings")
            Button("Try Again", systemImage: "arrow.clockwise") { request(id) }
                .disabled(model.busy || model.checking)
        case .empty:
            Text("No suggestions for this track.")
            Button("OK") { readings.dismissNotice(for: id) }
        }
    }

    private func cancel(_ id: UUID) {
        if readings.selection == id { readings.cancel() }
    }

    @ViewBuilder private func status(for id: UUID) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                                                 : AnyLayout(HStackLayout(spacing: 8))
        if let progress {
            layout {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(progress)
                        if case .downloading(let bytes) = model.phase, let total = model.manifest?.bytes {
                            Text("\(bytes, format: .byteCount(style: .file, spellsOutZero: false)) of \(total, format: .byteCount(style: .file))")
                                .font(.caption).monospacedDigit()
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button { cancel(id) } label: { actionTitle("Cancel") }
                    .accessibilityLabel("Cancel Japanese Readings")
            }
        } else if case .failed(let detail) = readings.phase {
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Couldn’t Suggest Readings").fontWeight(.medium)
                    if let detail { Text(detail).font(.footnote) }
                }
                .accessibilityElement(children: .combine)
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    Button { request(id) } label: { actionTitle("Try Again") }
                        .disabled(model.busy || model.checking)
                    dismiss(id)
                }
            }
        } else if readings.phase == .empty {
            HStack(spacing: 8) {
                Text("No suggestions for this track.").frame(maxWidth: .infinity, alignment: .leading)
                dismiss(id)
            }
        }
    }

    private func actionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).fontWeight(.semibold).foregroundStyle(WharfColor.accent)
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            .fixedSize(horizontal: true, vertical: false)
    }

    private func dismiss(_ id: UUID) -> some View {
        Button { readings.dismissNotice(for: id) } label: {
            Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Dismiss")
    }
}

/// Inline feedback only while a request needs attention. Keep the lyric text
/// and both the timing and transport controls available throughout the pass.
struct TrackReadingStatus: View {
    let readings: TrackReadings
    var body: some View {
        TrackReadingMenuItems(readings: readings, inline: true)
            .trackReadingPresentation(readings: readings)
    }
}
