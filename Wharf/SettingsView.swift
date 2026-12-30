import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage(HomeView.key) private var savedView = HomeView.list.rawValue
    @State private var showLicences = false
    @ObservedObject private var lyricsPreferences = LyricsPreferences.shared
    @State private var lyricsConfirmation: LyricsPreferences.Snapshot?
    @State private var sheetWidth: CGFloat = 390

    private var twoColumns: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && savedView == HomeView.grid.rawValue && !dynamicTypeSize.isAccessibilitySize && sheetWidth - 32 >= 484
    }

    private var valueUnderLabel: Bool { dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if twoColumns {
                        HStack(alignment: .top, spacing: 12) {
                            appearanceCard.frame(maxWidth: .infinity)
                            if PlayedMusicPolicy.manualAvailable {
                                musicCard.frame(maxWidth: .infinity)
                            } else {
                                storageCard(beside: false, footerInside: true).frame(maxWidth: .infinity)
                            }
                        }
                        if PlayedMusicPolicy.manualAvailable {
                            storageCard(beside: true, footerInside: false)
                        } else {
                            musicCard
                        }
                    } else {
                        appearanceCard
                        musicCard
                        storageCard(beside: !valueUnderLabel, footerInside: false)
                    }
                    aboutCard
                    creditCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(WharfColor.page.ignoresSafeArea())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sheetWidth = $0 }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: PlaybackCacheLimitRoute.self) { _ in
                if OfflinePlaybackPilot.enabled { PlaybackCacheLimitView(store: model.offlinePlayback) }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
            .sheet(isPresented: $showLicences) { LicencesView() }
            .alert("Turn On Online Lyrics?", isPresented: showsLyricsConfirmation, presenting: lyricsConfirmation) { snapshot in
                Button("Cancel", role: .cancel) { }
                Button("Turn On") { lyricsPreferences.confirmEnable(snapshot) }
            } message: { snapshot in
                if LyricsServerConfiguration.isDefaultEndpoint(snapshot.serverURL) {
                    Text("When lyrics aren’t in your files, Wharf sends available track details (title, artist, album and duration) to LRCLIB to look them up. LRCLIB and its hosting providers can see your IP address and that the request came from Wharf. Wharf doesn’t send audio or account details. You can turn this off in Settings under Music.")
                } else {
                    let host = LyricsServerConfiguration.displayHost(at: snapshot.serverURL)
                    Text("When lyrics aren’t in your files, Wharf sends available track details (title, artist, album and duration) to \(host) to look them up. \(host) and its hosting providers can see your IP address and that the request came from Wharf. Wharf doesn’t send audio or account details. You can turn this off in Settings under Music.")
                }
            }
        }
        .presentationDetents([.large])
        .accessibilityIdentifier("settings-sheet")
    }

    private var appearanceCard: some View {
        VStack(spacing: 0) {
            settingsHeader("Appearance")
            appearanceRow("System", value: "system")
            settingsSeparator()
            appearanceRow("Light", value: "light")
            settingsSeparator()
            appearanceRow("Dark", value: "dark")
        }
        .padding(.bottom, 4)
        .wharfCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Appearance")
    }

    private func appearanceRow(_ title: LocalizedStringKey, value: String) -> some View {
        let selected = appearance == value
        return Button { appearance = value } label: {
            HStack(spacing: 12) {
                Text(title).font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(WharfColor.accent)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("appearance-\(value)")
    }

    private var showsLyricsConfirmation: Binding<Bool> {
        Binding(get: { lyricsConfirmation != nil }, set: { if !$0 { lyricsConfirmation = nil } })
    }

    private var lyricsToggle: Binding<Bool> {
        Binding(get: { lyricsPreferences.lookUpOnline }, set: { enabled in
            if enabled, !lyricsPreferences.lookUpOnline {
                lyricsConfirmation = lyricsPreferences.snapshot
            } else if !enabled {
                lyricsPreferences.disable()
            }
        })
    }

    private var musicCard: some View {
        VStack(spacing: 0) {
            let showsModel = LyricModelController.shared.isAvailable
            let showsReader = JapaneseReaderModel.shared.isAvailable
            if showsModel || showsReader { settingsHeader("Music") }
            if showsModel {
                LyricModelControls(offline: model.offline).padding(.bottom, 14)
            }
            if showsReader {
                JapaneseReaderControls(offline: model.offline).padding(.bottom, 14)
            }
            VStack(spacing: 0) {
                if !showsModel && !showsReader { settingsHeader("Music") }
                Toggle(isOn: lyricsToggle) {
                    Text("Look Up Lyrics Online").font(.body).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(SettingsSwitchStyle())
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .accessibilityIdentifier("lyrics-lookup")
            }
            .wharfCard()
            Text("Wharf uses lyrics from your files first. Online lookup is optional.")
                .font(.footnote)
                .foregroundStyle(WharfColor.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 4)
        }
    }

    private func storageCard(beside: Bool, footerInside: Bool) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                MediaStorageSection(sizeBeside: beside, footerInside: footerInside || OfflinePlaybackPilot.enabled || PlayedMusicPolicy.manualAvailable)
                if PlayedMusicPolicy.manualAvailable {
                    settingsSeparator()
                    CachedMusicStorage()
                } else if OfflinePlaybackPilot.enabled {
                    settingsSeparator()
                    PlaybackCacheControls(store: model.offlinePlayback)
                    if footerInside {
                        playbackCacheFooter
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                            .padding(.bottom, 16)
                    }
                }
            }
            .wharfCard()
            if !footerInside && OfflinePlaybackPilot.enabled {
                playbackCacheFooter
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 2)
            } else if !footerInside && !PlayedMusicPolicy.manualAvailable {
                MediaStorageSection.footer
                    .padding(.top, 4)
            }
        }
    }

    private var playbackCacheFooter: some View {
        Text("Wharf may remove items you haven’t played recently to make room. iOS can also clear cached media. Files saved with Download… aren’t affected.")
            .font(.footnote)
            .foregroundStyle(WharfColor.mutedForeground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var aboutCard: some View {
        VStack(spacing: 0) {
            settingsHeader("About")
            Group {
                if valueUnderLabel {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Version").font(.body)
                        Text(verbatim: version).font(.body).foregroundStyle(SettingsColor.value)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack {
                        Text("Version").font(.body)
                        Spacer(minLength: 8)
                        Text(verbatim: version).font(.body).foregroundStyle(SettingsColor.value)
                    }
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .accessibilityElement(children: .combine)
            settingsSeparator()
            Button { showLicences = true } label: {
                HStack {
                    Text("Open Source Licences").font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("open-source-licences")
            settingsSeparator()
            Link(destination: URL(string: "https://wharf.ieb.app/privacy/")!) {
                HStack {
                    Text("Privacy Policy").font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.right")
                        .font(.footnote.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("privacy-policy")
        }
        .padding(.bottom, 4)
        .wharfCard()
    }

    private var creditCard: some View {
        MadeWithAirBuild(.compact)
            .frame(minHeight: 52)
            .wharfCard()
    }

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }
}

private struct PlaybackCacheLimitRoute: Hashable { }

enum PlaybackCacheLimit {
    static let choices: [Int64] = [0, 1_000_000_000, 4_000_000_000, 8_000_000_000]

    static func label(_ bytes: Int64) -> Text {
        if bytes == 0 { return Text("Off") }
        return Text(verbatim: formattedBytes(bytes))
    }

    static func formattedBytes(_ bytes: Int64) -> String {
        if bytes != 0 { return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal) }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .decimal
        formatter.allowedUnits = .useBytes
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: bytes)
    }
}

private struct PlaybackCacheLimitView: View {
    @Environment(\.dismiss) private var dismiss
    let store: OfflinePlaybackStore

    var body: some View {
        Form {
            Section {
                Picker("Playback Cache Limit", selection: Binding(get: { store.limitBytes }, set: { bytes in
                    store.setLimit(bytes)
                    dismiss()
                })) {
                    ForEach(PlaybackCacheLimit.choices, id: \.self) { bytes in
                        PlaybackCacheLimit.label(bytes).tag(bytes)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } footer: {
                Text("The limit applies to completed copies. Wharf may use extra space while saving and checking a new copy, before removing older ones.")
            }
        }
        .navigationTitle("Playback Cache Limit")
        .navigationBarTitleDisplayMode(.inline)
        .tint(WharfColor.accent)
    }
}

private struct PlaybackCacheControls: View {
    let store: OfflinePlaybackStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState private var focus: Focus?
    @State private var confirmingClear = false
    @State private var clearConfirmed = false

    private enum Focus: Hashable { case clear, usage }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            settingsHeader("Playback Cache")
            NavigationLink(value: PlaybackCacheLimitRoute()) {
                HStack(spacing: 8) {
                    if dynamicTypeSize.isAccessibilitySize {
                        stackedLimit
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Text("Playback Cache Limit").fixedSize()
                                Spacer(minLength: 8)
                                limitValue.fixedSize()
                            }
                            stackedLimit
                        }
                    }
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .font(.body)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback Cache Limit")
            .accessibilityValue(PlaybackCacheLimit.label(store.limitBytes))
            .accessibilityIdentifier("playback-cache-limit")
            settingsSeparator()
            Group {
                if let bytes = store.usedBytes {
                    Text("\(PlaybackCacheLimit.formattedBytes(bytes)) used")
                } else {
                    Text(verbatim: "—")
                        .accessibilityLabel("Playback cache usage unavailable")
                }
            }
            .font(.body)
            .foregroundStyle(SettingsColor.value)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .accessibilityFocused($focus, equals: .usage)
            .accessibilityIdentifier("playback-cache-usage")
            settingsSeparator()
            Button(role: .destructive) { confirmingClear = true } label: {
                Text("Clear Playback Cache")
                    .foregroundStyle(store.canClear ? WharfColor.error : WharfColor.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!store.canClear)
            .accessibilityFocused($focus, equals: .clear)
            .accessibilityIdentifier("clear-playback-cache")
            if store.loadFailed {
                Text("Couldn't Load Files")
                    .font(.footnote)
                    .foregroundStyle(WharfColor.mutedForeground)
                    .padding(.horizontal, 16)
                Button("Try Again") { store.reconcile() }
                    .frame(minHeight: 44)
                    .padding(.horizontal, 16)
            } else if store.pendingRemoval {
                Text("Playback cache cleanup is pending.")
                    .font(.footnote)
                    .foregroundStyle(WharfColor.mutedForeground)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .alert("Clear Playback Cache?", isPresented: $confirmingClear) {
            Button("Clear Playback Cache", role: .destructive) {
                clearConfirmed = true
                store.clear()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This removes cached music and videos from Offline Playback. Files saved with Download… stay where they are.")
        }
        .onChange(of: confirmingClear) { _, presenting in
            guard !presenting, clearConfirmed else { return }
            clearConfirmed = false
            Task { @MainActor in
                await Task.yield()
                focus = store.canClear ? .clear : .usage
            }
        }
    }

    private var limitValue: some View {
        PlaybackCacheLimit.label(store.limitBytes).foregroundStyle(SettingsColor.value)
    }

    private var stackedLimit: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Playback Cache Limit")
            limitValue
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep the native switch's accessibility and interaction.
struct SettingsSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) { configuration.label }
            .toggleStyle(.switch)
            .tint(WharfColor.accent)
    }
}

struct LicencesView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Source code for the unmodified MPL libraries is available here under the terms in the notices below.")
                        Link("go-cleanhttp 0.5.2 source", destination: URL(string: "https://proxy.golang.org/github.com/hashicorp/go-cleanhttp/@v/v0.5.2.zip")!)
                        Link("go-retryablehttp 0.7.8 source", destination: URL(string: "https://proxy.golang.org/github.com/hashicorp/go-retryablehttp/@v/v0.7.8.zip")!)
                        Link("go-uuid 1.0.3 source", destination: URL(string: "https://proxy.golang.org/github.com/hashicorp/go-uuid/@v/v1.0.3.zip")!)
                    }
                    .padding(.bottom, 12)
                    ForEach(Self.noticeSections.indices, id: \.self) { index in
                        Text(verbatim: Self.noticeSections[index])
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .font(.footnote)
                .padding(20)
            }
            .background(Color(.systemBackground))
            .navigationTitle("Open Source Licences")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // Lay out bounded portions as they become visible, rather than the entire
    // dependency notice in one Text view. Joining the portions preserves every character.
    static let noticeSections = sections(of: notice)

    static func sections(of text: String, limit: Int = 4096) -> [String] {
        precondition(limit > 0)
        var result: [String] = []
        var remaining = text[...]
        while !remaining.isEmpty {
            let window = remaining.prefix(limit)
            var end = window.endIndex
            // Keep the separator. Only a run with no whitespace needs a hard character break.
            if end < text.endIndex,
               let boundary = window.lastIndex(where: \.isNewline) ?? window.lastIndex(where: \.isWhitespace) {
                end = text.index(after: boundary)
            }
            result.append(String(remaining[..<end]))
            remaining = remaining[end...]
        }
        return result
    }

    static var notice: String {
        func load(_ resource: String) -> String? {
            guard let url = Bundle.main.url(forResource: resource, withExtension: "txt") else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
        // Keep the font and editor notices independent of the generated Go graph.
        let fonts = load("Poster-Licences") ?? load("DelaGothicOne-OFL").map { "Dela Gothic One\n\n" + $0 }
        let engine = load("ThirdPartyLicences") ?? fallbackNotice
        let notices: [String?] = [fonts, load("TelegramLicences"), engine, load("EditorLicences")]
        return notices.compactMap { $0 }.joined(separator: "\n\n" + String(repeating: "=", count: 78) + "\n\n")
    }

    static let fallbackNotice = """
    Wharf includes rclone.

    Copyright (C) 2012 by Nick Craig-Wood http://www.craig-wood.com/nick/

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

    rclone also includes Go dependencies under BSD-style licenses, including golang.org/x/crypto.
    """
}
