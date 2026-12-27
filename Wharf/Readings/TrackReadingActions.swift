import SwiftUI

private extension EnvironmentValues {
    @Entry var readingConsent: Binding<Bool>? = nil
}

/// Present outside Menu's transient content. Each surface owns its own sheet:
/// Lyrics may still be mounted under a full-screen Karaoke presentation.
private struct ReadingPresentation: ViewModifier {
    let preference: JapaneseReadingPreference
    @State private var consent = false

    init(preference: JapaneseReadingPreference) { self.preference = preference }

    func body(content: Content) -> some View {
        content
            .environment(\.readingConsent, $consent)
            .task {
                let model = JapaneseReaderModel.shared
                if model.checking { await model.refresh() }
            }
            .sheet(isPresented: $consent) {
                JapaneseReaderConsent(action: .turnOn, preference: preference)
            }
    }
}

extension View {
    @MainActor func trackReadingPresentation(readings: TrackReadings) -> some View {
        modifier(ReadingPresentation(preference: readings.preference))
    }
}

/// The same switch in Settings and both options menus. Even while suggestions
/// are running, turning them off must remain available.
struct JapaneseReadingToggle: View {
    let preference: JapaneseReadingPreference
    let askToDownload: () -> Void
    @ObservedObject private var model = JapaneseReaderModel.shared

    init(preference: JapaneseReadingPreference, askToDownload: @escaping () -> Void) {
        self.preference = preference
        self.askToDownload = askToDownload
    }

    private var canTurnOn: Bool {
        preference.pendingDownload == nil && !model.checking && !model.busy && model.failure != .check
    }

    var body: some View {
        Toggle(isOn: Binding(get: { preference.enabled }, set: { enabled in
            if !enabled {
                preference.turnOff()
            } else if canTurnOn, !preference.enableIfInstalled() {
                askToDownload()
            }
        })) {
            Text("Suggest Japanese Readings").fixedSize(horizontal: false, vertical: true)
        }
        .disabled(!preference.enabled && !canTurnOn)
        .accessibilityIdentifier("japanese-readings-suggest")
        .accessibilityHint("Applies to all songs. Readings marked in the lyrics stay visible.")
    }
}

struct TrackReadingActions: View {
    let readings: TrackReadings
    var isAvailable: Bool { JapaneseReaderModel.shared.isAvailable }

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
    @ObservedObject private var model = JapaneseReaderModel.shared
    @Environment(\.readingConsent) private var consent

    init(readings: TrackReadings) { self.readings = readings }

    var body: some View {
        if model.isAvailable {
            let preference = readings.preference
            JapaneseReadingToggle(preference: preference) { consent?.wrappedValue = true }
            if preference.enabling {
                Text(model.setupProgress)
                Button("Cancel", systemImage: "xmark.circle") { preference.turnOff() }
                    .accessibilityLabel(model.cancelLabel)
            } else if model.failure == .check && !preference.enabled {
                // A failed local check isn't consent to fetch a replacement.
                Button("Try Again", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .disabled(model.busy)
            } else if let issue = preference.setupIssue, model.failure != nil, !model.installed {
                Text(issue.message)
            }
        }
    }
}

private extension JapaneseReaderModel {
    var setupProgress: LocalizedStringKey {
        switch phase {
        case .idle: "Checking model…"
        case .downloading: "Downloading model…"
        case .installing: "Installing model…"
        case .removing: "Removing model…"
        }
    }
}

/// Inline feedback is for an explicit installation only. Ordinary song changes,
/// including tracks with no applicable readings, never put up a notice.
struct TrackReadingStatus: View {
    let readings: TrackReadings
    @ObservedObject private var model = JapaneseReaderModel.shared
    @Environment(\.dynamicTypeSize) private var typeSize

    init(readings: TrackReadings) { self.readings = readings }

    var body: some View {
        if readings.preference.enabling {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                                                     : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(model.setupProgress)
                        if case .downloading(let bytes) = model.phase, let total = model.manifest?.bytes {
                            Text("\(bytes, format: .byteCount(style: .file, spellsOutZero: false)) of \(total, format: .byteCount(style: .file))")
                                .font(.caption).monospacedDigit()
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button { readings.preference.turnOff() } label: {
                    Text("Cancel").fontWeight(.semibold).foregroundStyle(WharfColor.accent)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        .fixedSize(horizontal: true, vertical: false)
                }
                .accessibilityLabel(model.cancelLabel)
            }
            .buttonStyle(.plain)
            .font(.subheadline)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
