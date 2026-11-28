import SwiftUI

struct SettingsView: View {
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
                            storageCard(beside: false, footerInside: true).frame(maxWidth: .infinity)
                        }
                    } else {
                        appearanceCard
                        musicCard
                        storageCard(beside: !valueUnderLabel, footerInside: false)
                        aboutCard
                        creditCard
                    }
                    if twoColumns {
                        musicCard
                        aboutCard
                        creditCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(WharfColor.page.ignoresSafeArea())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sheetWidth = $0 }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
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
            VStack(spacing: 0) {
                settingsHeader("Music")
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
                .foregroundStyle(SettingsColor.footer)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 4)
        }
    }

    private func storageCard(beside: Bool, footerInside: Bool) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                MediaStorageSection(sizeBeside: beside, footerInside: footerInside)
            }
            .wharfCard()
            if !footerInside {
                Text("Wharf keeps thumbnails, artwork and track details from your files on this device so it doesn't have to read them again. Clearing them doesn't change your files.")
                    .font(.footnote)
                    .foregroundStyle(SettingsColor.footer)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
            }
        }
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

/// Keep the native switch's accessibility and interaction.
struct SettingsSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) { configuration.label }
            .toggleStyle(.switch)
            .tint(WharfColor.accent)
    }
}

private extension SettingsColor {
    static var offTrack: Color { WharfColor.dynamic(light: 0xE9E9EB, dark: 0x39393D) }
}

struct LicencesView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Text("Source code for the unmodified MPL libraries is available here under the terms in the notices below.")
                    Link("go-cleanhttp 0.5.2 source", destination: URL(string: "https://proxy.golang.org/github.com/hashicorp/go-cleanhttp/@v/v0.5.2.zip")!)
                    Link("go-retryablehttp 0.7.8 source", destination: URL(string: "https://proxy.golang.org/github.com/hashicorp/go-retryablehttp/@v/v0.7.8.zip")!)
                    Link("go-uuid 1.0.3 source", destination: URL(string: "https://proxy.golang.org/github.com/hashicorp/go-uuid/@v/v1.0.3.zip")!)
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
    static let noticeSections: [String] = {
        let text = notice
        var result: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: 4096, limitedBy: text.endIndex) ?? text.endIndex
            result.append(String(text[start..<end]))
            start = end
        }
        return result
    }()

    static var notice: String {
        guard let url = Bundle.main.url(forResource: "ThirdPartyLicences", withExtension: "txt"),
              let contents = try? String(contentsOf: url, encoding: .utf8) else { return fallbackNotice }
        // The editor's Swift packages are listed separately; generate-licenses.sh
        // rewrites ThirdPartyLicences.txt from the Go graph only.
        if let editorURL = Bundle.main.url(forResource: "EditorLicences", withExtension: "txt"),
           let editor = try? String(contentsOf: editorURL, encoding: .utf8) {
            return contents + "\n\n" + String(repeating: "=", count: 78) + "\n\n" + editor
        }
        return contents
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
