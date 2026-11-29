import SwiftUI

struct DropboxSampleSetup: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = "Dropbox"
    @State private var attempt: UUID?
    @State private var failed = false
    @State private var confirmDiscard = false
    let onConnected: () -> Void

    private var dirty: Bool { name != "Dropbox" }

    var body: some View {
        if DropboxSample.enabled {
            Form {
                Section {
                    Text("Browse sample files without signing in to Dropbox.")
                }
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Name").accessibilityHidden(true)
                        TextField("Name", text: $name, prompt: Text("Dropbox"))
                            .accessibilityIdentifier("dropbox-sample-name")
                            .disabled(attempt != nil)
                    }
                } footer: {
                    Text("Choose a name for this connection.").foregroundStyle(WharfColor.mutedForeground)
                }
                Section {
                    if failed {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(DropboxSample.errorTitle).font(.headline)
                            Text(DropboxSample.errorDetail).foregroundStyle(WharfColor.mutedForeground)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if attempt != nil {
                        ProgressView("Connecting to Sample…").frame(minHeight: 48)
                    } else {
                        Button {
                            guard DropboxSample.enabled, attempt == nil else { return }
                            failed = false
                            attempt = UUID()
                        } label: {
                            Text(failed ? "Try Again" : "Connect to Sample")
                                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        }
                        .accessibilityIdentifier("dropbox-sample-connect")
                        .tint(WharfColor.accent)
                    }
                }
            }
            .navigationTitle("Dropbox Sample")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(dirty)
            .interactiveDismissDisabled(dirty)
            .toolbar {
                if dirty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back", systemImage: "chevron.backward") {
                            attempt = nil
                            confirmDiscard = true
                        }
                    }
                }
            }
            .confirmationDialog("Discard Changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .task(id: attempt) { [attempt, name] in
                guard let attempt else { return }
                await Task.yield()
                await connect(attempt, name: name)
            }
            .onDisappear { attempt = nil }
        } else {
            ContentUnavailableView("Connection Unavailable", systemImage: "folder")
        }
    }

    @MainActor private func connect(_ id: UUID, name: String) {
        guard attempt == id, !Task.isCancelled else { return }
        do {
            try model.connectDropboxSample(name: name)
            onConnected()
        } catch is CancellationError {
            // An abandoned attempt never surfaces a failure.
        } catch {
            failed = true
        }
        attempt = nil
    }
}

struct DropboxSamplePreview: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var failed = false
    let location: LocationRef
    let item: EngineItem

    var body: some View {
        NavigationStack {
            Group {
                if model.dropboxConnection(for: location) == nil {
                    ContentUnavailableView("Connection Unavailable", systemImage: "folder")
                } else if !DropboxSample.canPreview(path: item.path) {
                    ContentUnavailableView("Preview Not Available", systemImage: "doc")
                } else if let text {
                    ScrollView {
                        Text(verbatim: text).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .accessibilityIdentifier("dropbox-sample-preview")
                } else if failed {
                    ContentUnavailableView {
                        Label(DropboxSample.errorTitle, systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(DropboxSample.errorDetail)
                    } actions: {
                        Button("Try Again") { read() }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(model.dropboxConnection(for: location) == nil ? "" : item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task {
            if !Task.isCancelled, DropboxSample.canPreview(path: item.path) { read() }
        }
    }

    @MainActor private func read() {
        do { text = try model.dropboxPreview(location: location, path: item.path); failed = false }
        catch { text = nil; failed = true }
    }
}
