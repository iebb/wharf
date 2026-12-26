import SwiftUI

/// Shared by Settings and the song action. No recording or lyric data enters this controller.
@MainActor
final class JapaneseReaderModel: ObservableObject {
    static let shared = JapaneseReaderModel(manifest: JapaneseReaderPin.current)
    typealias Phase = LyricModelController.Phase

    enum Failure: LocalizedError, Equatable {
        case unavailable, notInstalled, busy, check, offline, space(Int64?)
        case download, verification, installation, removal

        var message: String {
            switch self {
            case .unavailable: String(localized: "Japanese Readings isn’t available on this device.")
            case .notInstalled: String(localized: "Japanese Readings isn’t installed.")
            case .busy: String(localized: "Japanese Readings is in use. Try again when it’s finished.")
            case .check: String(localized: "Couldn’t Check Japanese Readings")
            case .offline: String(localized: "Connect to the internet to download Japanese Readings.")
            case .space(let bytes?): String(localized: "Free up another \(bytes.formatted(.byteCount(style: .file))) to install Japanese Readings.")
            case .space(nil): String(localized: "Free up space on this device, then try again.")
            case .download: String(localized: "Couldn’t Download Japanese Readings")
            case .verification: String(localized: "Wharf couldn’t verify the model.")
            case .installation: String(localized: "Couldn’t Install Japanese Readings")
            case .removal: String(localized: "Couldn’t Remove Japanese Readings")
            }
        }

        var errorDescription: String? { message }
    }

    let manifest: LyricModelStore.Manifest?
    private let store: LyricModelStore
    private var operation: Task<URL?, Error>?
    private var operationID = UUID()
    private var confirmed = false
    @Published private(set) var localModel = LyricModelStore.LocalModel.missing
    @Published private(set) var phase = Phase.idle
    @Published private(set) var checking: Bool
    @Published private(set) var inUse = false
    @Published private(set) var failure: Failure?

    init(manifest: LyricModelStore.Manifest?, applicationSupport: URL = .applicationSupportDirectory) {
        store = LyricModelStore(applicationSupport: applicationSupport, family: .readings)
        if let manifest, (try? manifest.validate(for: .readings)) != nil {
            self.manifest = manifest
        } else {
            self.manifest = nil
        }
        checking = self.manifest != nil
    }

    var isAvailable: Bool { manifest != nil }
    var installed: Bool { localModel.verifiedFolder != nil }
    var busy: Bool { operation != nil || phase != .idle || inUse }
    fileprivate var canReclaim: Bool { localModel == .otherVersion || localModel == .corrupt }

    func refresh() async {
        guard !busy else { return }
        _ = try? await requireModel(allowDownload: false)
    }

    /// Join an existing check/transfer. Only explicit consent can promote a local
    /// check to a download; an I/O failure never starts a replacement.
    func requireModel(allowDownload: Bool) async throws -> URL {
        try Task.checkCancellation()
        guard let manifest else { throw Failure.unavailable }
        guard !inUse, phase != .removing else { throw Failure.busy }
        if allowDownload { confirmed = true }
        let request: Task<URL?, Error>
        if let operation {
            request = operation
        } else {
            let id = UUID()
            operationID = id
            request = Task { try await prepare(manifest, id: id) }
            operation = request
            checking = true
        }
        let result = await request.result
        try Task.checkCancellation()
        guard let folder = try result.get(), localModel.verifiedFolder == folder, phase != .removing else {
            throw failure == .verification ? Failure.verification : Failure.notInstalled
        }
        return folder
    }

    private func prepare(_ pin: LyricModelStore.Manifest, id: UUID) async throws -> URL? {
        defer { operation = nil; confirmed = false; checking = false; phase = .idle }
        do {
            localModel = try await store.localModel(pin)
            try Task.checkCancellation()
            if let folder = localModel.verifiedFolder {
                failure = nil
                return folder
            }
            if localModel == .corrupt { failure = .verification }
            else if failure == .check { failure = nil }
            guard confirmed else { return nil }
            failure = nil
            checking = false
            phase = .downloading(0)
            let total = pin.bytes
            let folder = try await store.install(pin) { received in
                Task { @MainActor in
                    guard self.operationID == id, case .downloading(let previous) = self.phase,
                          received > previous, received <= total else { return }
                    self.phase = received == total ? .installing : .downloading(received)
                }
            }
            // Cancellation after the atomic swap stops the song action, not publication.
            localModel = .verified(folder)
            try Task.checkCancellation()
            return folder
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            let issue: Failure
            if checking {
                localModel = .missing
                issue = .check
            } else {
                issue = await installationFailure(error)
            }
            try Task.checkCancellation()
            failure = issue
            throw issue
        }
    }

    fileprivate func shortfall() async -> Int64? {
        guard let manifest else { return nil }
        return await store.installationShortfall(for: manifest)
    }

    private func installationFailure(_ error: Error) async -> Failure {
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC {
            return .space(await shortfall())
        }
        if let urlError = error as? URLError { return urlError.code == .notConnectedToInternet ? .offline : .download }
        switch error as? LyricModelStore.Failure {
        case .invalidManifest: return .unavailable
        case .capacity: return .space(await shortfall())
        case .network, .response: return .download
        case .length, .checksum, .layout: return .verification
        case .busy: return .busy
        default: return .installation
        }
    }

    // A song change can cancel its own waiter without aborting another screen’s install.
    func cancel() { operation?.cancel() }

    func beginUse() -> Bool {
        guard installed, !checking, !busy else { return false }
        inUse = true
        return true
    }

    func endUse() { inUse = false }

    func remove() async {
        guard let manifest, !busy, !checking, installed || canReclaim else { return }
        phase = .removing
        defer { phase = .idle }
        do {
            try await store.remove()
            localModel = .missing
            failure = nil
        } catch {
            if let local = try? await store.localModel(manifest) { localModel = local }
            failure = localModel == .missing ? nil : .removal
        }
    }
}

// MARK: - Settings → Music

struct JapaneseReaderControls: View {
    let offline: Bool
    @ObservedObject private var model = JapaneseReaderModel.shared
    @State private var showConsent = false
    @State private var showRemoval = false

    init(offline: Bool) { self.offline = offline }

    private var issue: JapaneseReaderModel.Failure? {
        offline && model.failure == .download ? .offline : model.failure
    }

    var body: some View {
        if let pin = model.manifest {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Japanese Readings").font(.headline).accessibilityAddTraits(.isHeader)
                    status(total: pin.bytes).font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 12)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("japanese-reader-status")
                Divider()
                actions
                ReaderCreditsLink(version: pin.version)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 6)
            .wharfCard()
            .task { await model.refresh() }
            .sheet(isPresented: $showConsent) {
                JapaneseReaderConsent(forSong: false) {
                    Task { _ = try? await model.requireModel(allowDownload: true) }
                }
            }
            .confirmationDialog("Remove Japanese Readings Model?", isPresented: $showRemoval, titleVisibility: .visible) {
                Button("Remove Model", role: .destructive) { Task { await model.remove() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the model, not your saved lyrics or the readings included in them.")
            }
            .onChange(of: model.busy) { _, busy in if busy { showRemoval = false } }
            .onChange(of: model.failure) { _, _ in
                if let issue { AccessibilityNotification.Announcement(issue.message).post() }
            }
        }
    }

    @ViewBuilder private func status(total: Int64) -> some View {
        switch model.phase {
        case .downloading(let bytes):
            Text("Downloading model…")
            ProgressView(value: Double(bytes), total: Double(total)).accessibilityHidden(true)
            Text("\(bytes, format: .byteCount(style: .file, spellsOutZero: false)) of \(total, format: .byteCount(style: .file))").monospacedDigit()
        case .installing: Text("Installing model…")
        case .removing: Text("Removing model…")
        case .idle where model.inUse: Text("Suggesting readings…")
        case .idle where model.checking: Text("Checking model…")
        case .idle:
            if model.installed {
                Text("Installed · \(total, format: .byteCount(style: .file))")
            } else if issue == nil {
                Text("Not Installed · \(total, format: .byteCount(style: .file))")
            }
            if let issue { Text(issue.message).foregroundStyle(WharfColor.error) }
        }
    }

    @ViewBuilder private var actions: some View {
        switch model.phase {
        case .downloading, .installing:
            row("Cancel") { model.cancel() }
                .accessibilityLabel("Cancel Japanese Readings Installation")
        case .idle where !model.busy && !model.checking:
            if model.failure == .check {
                row("Try Again") { Task { await model.refresh() } }
            } else {
                if !model.installed {
                    row(downloadTitle) { showConsent = true }
                }
                if model.installed || model.canReclaim {
                    row(model.failure == .removal ? "Try Again" : "Remove Model", role: .destructive) { showRemoval = true }
                }
            }
        default: EmptyView()
        }
    }

    private var downloadTitle: LocalizedStringKey {
        switch model.failure {
        case .verification: "Download Again"
        case .offline, .download, .installation, .space: "Try Again"
        default: "Download Model"
        }
    }

    private func row(_ title: LocalizedStringKey, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Button(role: role, action: action) {
                Text(title).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.wharfRowAction)
            .accessibilityIdentifier(role == .destructive ? "japanese-reader-remove" : "japanese-reader-action")
            Divider()
        }
    }
}

// MARK: - Consent and bundled attribution

struct JapaneseReaderConsent: View {
    let forSong: Bool
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @State private var shortfall: Int64?
    @State private var ready = false
    private let model = JapaneseReaderModel.shared

    init(forSong: Bool, onConfirm: @escaping () -> Void) {
        self.forSong = forSong
        self.onConfirm = onConfirm
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let pin = model.manifest {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Download Japanese Readings?").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text("Wharf checks the surrounding words to spot readings in parentheses and suggest missing ones. It does this on your device without uploading your lyrics. Suggestions can be wrong.")
                        Divider()
                        measurement("Download from GitHub", bytes: pin.bytes)
                        Divider()
                        measurement("Free space needed to install", bytes: pin.requiredBytes)
                        if let shortfall {
                            Text(JapaneseReaderModel.Failure.space(shortfall).message).foregroundStyle(WharfColor.error)
                        }
                        ReaderCreditsLink(version: pin.version)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button {
                    guard ready else { return }
                    ready = false
                    if shortfall != nil {
                        Task { await checkSpace() }
                    } else {
                        dismiss()
                        onConfirm()
                    }
                } label: {
                    if shortfall != nil { Text("Try Again") }
                    else if forSong { Text("Download and Suggest") }
                    else { Text("Download Model") }
                }
                .buttonStyle(.wharfPrimary)
                .disabled(!ready)
                .accessibilityIdentifier("japanese-reader-confirm")
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(NowPlayingPalette.surface(scheme))
            }
            .background(NowPlayingPalette.surface(scheme))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents(typeSize >= .xLarge ? [.large] : [.medium, .large])
        .task {
            guard model.isAvailable else { dismiss(); return }
            await checkSpace()
        }
    }

    private func checkSpace() async {
        shortfall = await model.shortfall()
        ready = true
    }

    private func measurement(_ title: LocalizedStringKey, bytes: Int64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text("\(bytes, format: .byteCount(style: .file, includesActualByteCount: true))")
                .foregroundStyle(WharfColor.mutedForeground).monospacedDigit()
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

private struct ReaderCreditsLink: View {
    let version: String

    var body: some View {
        NavigationLink {
            List {
                Section("Sources and Licences") {
                    Link("Wharf Models on GitHub", destination: URL(string: "https://github.com/iebb/wharf-models")!)
                    Link("ja-furigana", destination: URL(string: "https://huggingface.co/didmar/ja-furigana")!)
                    Link("JMdict", destination: URL(string: "https://www.edrdg.org/wiki/index.php/JMdict-EDICT_Dictionary_Project")!)
                    Link("KANJIDIC", destination: URL(string: "https://www.edrdg.org/wiki/index.php/KANJIDIC_Project")!)
                    Link("EDRDG Licence", destination: URL(string: "https://www.edrdg.org/edrdg/licence.html")!)
                    Link("CC BY-SA 4.0", destination: URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")!)
                }
                Section {
                    Text("Version \(version)").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                    Text(verbatim: JapaneseReaderPin.credits).font(.footnote)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            .navigationTitle("Japanese Readings")
            .navigationBarTitleDisplayMode(.inline)
        } label: {
            HStack {
                Text("Model Credits and Licence")
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("japanese-reader-credits")
    }
}
