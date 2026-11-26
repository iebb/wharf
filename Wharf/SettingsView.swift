import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = "system"
    @State private var showLicences = false
    @ObservedObject private var lyricsPreferences = LyricsPreferences.shared
    @State private var lyricsServerDraft = ""
    @State private var lyricsServerError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section {
                    Toggle("Look Up Lyrics Online", isOn: $lyricsPreferences.lookUpOnline)
                } header: {
                    Text("Lyrics")
                } footer: {
                    Text("If lyrics aren’t in the song file or a matching lyrics file in the same folder, Wharf sends the song’s title, artist, album and duration to your selected lyrics server (LRCLIB by default). Turn this off to use only lyrics from your files.")
                }
                Section("Lyrics Server") {
                    TextField("https://lrclib.net", text: $lyricsServerDraft)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Lyrics Server")
                        .onSubmit { applyLyricsServer() }
                    Button("Apply Server") { applyLyricsServer() }
                        .disabled(lyricsServerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Use LRCLIB Default") {
                        lyricsServerDraft = LyricsServerConfiguration.defaultAddress
                        applyLyricsServer()
                    }
                    .disabled(lyricsPreferences.serverURL == LyricsServerConfiguration.defaultURL)
                    if let lyricsServerError {
                        Text(lyricsServerError).font(.caption).foregroundStyle(.red)
                    }
                    Text("Use an HTTPS LRCLIB-compatible server.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                MediaStorageSection()
                Section("About") {
                    LabeledContent("Version", value: version)
                    Button("Open Source Licences") { showLicences = true }
                }
                Section {
                    MadeWithAirBuild()
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showLicences) { LicencesView() }
        }
        .presentationDetents([.large])
        .onAppear { lyricsServerDraft = lyricsPreferences.serverURL.absoluteString }
    }

    private func applyLyricsServer() {
        guard let url = LyricsServerConfiguration.normalizedURL(from: lyricsServerDraft) else {
            lyricsServerError = "Enter a valid HTTPS server URL without a username or password."
            return
        }
        lyricsServerError = nil
        lyricsPreferences.setServer(url)
        lyricsServerDraft = url.absoluteString
    }

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }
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
