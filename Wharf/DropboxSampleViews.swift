import SwiftUI

struct SampleConnectionSetup: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var attempt: UUID?
    @State private var failed = false
    @State private var confirmDiscard = false
    let service: Service
    let onConnected: () -> Void

    init(service: Service, onConnected: @escaping () -> Void) {
        self.service = service
        self.onConnected = onConnected
        _name = State(initialValue: Self.defaultName(for: service))
    }

    private var isOneDrive: Bool { service == .oneDriveSample }
    private var isGoogleDrive: Bool { service == .googleDriveSample }
    private var enabled: Bool { isGoogleDrive ? GoogleDriveSample.enabled : (isOneDrive ? OneDriveSample.enabled : DropboxSample.enabled) }
    private static func defaultName(for service: Service) -> String {
        switch service {
        case .googleDriveSample: GoogleDriveSample.defaultName
        case .oneDriveSample: OneDriveSample.defaultName
        default: "Dropbox"
        }
    }
    private var defaultName: String { Self.defaultName(for: service) }
    private var sampleTitle: String { isGoogleDrive ? GoogleDriveSample.defaultName : (isOneDrive ? String(localized: "OneDrive Sample") : String(localized: "Dropbox Sample")) }
    private var identifier: String { isGoogleDrive ? "google-drive-sample" : (isOneDrive ? "onedrive-sample" : "dropbox-sample") }
    private var dirty: Bool { name != defaultName }

    var body: some View {
        if enabled {
            Form {
                Section {
                    if isGoogleDrive {
                        Text("Browse sample files without signing in to Google.")
                    } else if isOneDrive {
                        Text("Browse sample files without signing in to Microsoft.")
                    } else {
                        Text("Browse sample files without signing in to Dropbox.")
                    }
                }
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Name").accessibilityHidden(true)
                        TextField("Name", text: $name, prompt: Text(defaultName))
                            .accessibilityIdentifier("\(identifier)-name")
                            .disabled(attempt != nil)
                    }
                } footer: {
                    Text("Choose a name for this connection.").foregroundStyle(WharfColor.mutedForeground)
                }
                Section {
                    if failed {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(isGoogleDrive ? GoogleDriveSample.listingTitle : (isOneDrive ? OneDriveSample.listingTitle : DropboxSample.errorTitle)).font(.headline)
                            Text(DropboxSample.errorDetail).foregroundStyle(WharfColor.mutedForeground)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if attempt != nil {
                        ProgressView("Connecting to Sample…").frame(minHeight: 48)
                    } else {
                        Button {
                            guard enabled, attempt == nil else { return }
                            failed = false
                            attempt = UUID()
                        } label: {
                            Text(failed ? "Try Again" : "Connect to Sample")
                                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        }
                        .accessibilityIdentifier("\(identifier)-connect")
                        .tint(WharfColor.accent)
                    }
                }
            }
            .navigationTitle(sampleTitle)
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
                connect(attempt, name: name)
            }
            .onDisappear { attempt = nil }
        } else {
            ContentUnavailableView("Connection Unavailable", systemImage: "folder")
        }
    }

    @MainActor private func connect(_ id: UUID, name: String) {
        guard attempt == id, !Task.isCancelled else { return }
        do {
            if isGoogleDrive { try model.connectGoogleDriveSample(name: name) }
            else if isOneDrive { try model.connectOneDriveSample(name: name) }
            else { try model.connectDropboxSample(name: name) }
            onConnected()
        } catch is CancellationError {
            // An abandoned attempt never surfaces a failure.
        } catch {
            failed = true
        }
        attempt = nil
    }
}

struct SampleFilePreview: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var failed = false
    let location: LocationRef
    let item: EngineItem

    private var connection: Connection? { model.sampleConnection(for: location) }
    private var isOneDrive: Bool { connection?.service == .oneDriveSample }
    private var canPreview: Bool {
        guard connection != nil else { return false }
        return isOneDrive ? OneDriveSample.canPreview(path: item.path) : DropboxSample.canPreview(path: item.path)
    }

    var body: some View {
        NavigationStack {
            Group {
                if connection == nil {
                    ContentUnavailableView("Connection Unavailable", systemImage: "folder")
                } else if !canPreview {
                    ContentUnavailableView("Preview Not Available", systemImage: "doc")
                } else if let text {
                    ScrollView {
                        Text(verbatim: text).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .accessibilityIdentifier(isOneDrive ? "onedrive-sample-preview" : "dropbox-sample-preview")
                } else if failed {
                    ContentUnavailableView {
                        Label(isOneDrive ? OneDriveSample.openTitle(item.name) : DropboxSample.errorTitle, systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(DropboxSample.errorDetail).foregroundStyle(WharfColor.mutedForeground)
                    } actions: {
                        Button("Try Again") { read() }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(connection == nil ? "" : item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task {
            if !Task.isCancelled, canPreview { read() }
        }
    }

    @MainActor private func read() {
        do {
            text = try isOneDrive ? model.oneDrivePreview(location: location, path: item.path)
                : model.dropboxPreview(location: location, path: item.path)
            failed = false
        } catch is CancellationError {
            return
        } catch {
            text = nil
            failed = true
        }
    }
}
