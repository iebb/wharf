import SwiftUI

/// The model is device-wide. Neither this controller nor its store needs to know
/// which recording prompted an install. Only a confirmed request may start one.
@MainActor
final class LyricModelController: ObservableObject {
    static let shared = LyricModelController()

    enum Phase: Equatable {
        case idle, downloading(Int64), installing, removing
    }

    enum Failure: LocalizedError, Equatable {
        case unavailable, notInstalled, busy, check, offline, space(Int64?)
        case download, verification, installation, removal

        var message: String {
            switch self {
            case .unavailable: String(localized: "HyperSync isn’t available on this device.")
            case .notInstalled: String(localized: "HyperSync isn’t installed.")
            case .busy: String(localized: "HyperSync is in use. Try again when it’s finished.")
            case .check: String(localized: "Couldn’t Check HyperSync")
            case .offline: String(localized: "Connect to the internet to download HyperSync.")
            case .space(let bytes?):
                String(localized: "Not Enough Space\nFree up another \(bytes.formatted(.byteCount(style: .file))) to install HyperSync.")
            case .space(nil): String(localized: "Not Enough Space\nFree up space on this device, then try again.")
            case .download: String(localized: "Couldn’t Download HyperSync")
            case .verification: String(localized: "Wharf couldn’t verify the download.")
            case .installation: String(localized: "Couldn’t Install HyperSync")
            case .removal: String(localized: "Couldn’t Remove HyperSync")
            }
        }

        var errorDescription: String? { message }
    }

    #if DEBUG && targetEnvironment(simulator) && WHARF_LYRICS_DOWNLOAD_QA
    // The disposable run must never move or remove data outside this UUID.
    private let store: LyricModelStore = {
        guard let root = DebugDownloadLyricsSample.launch?.root else { preconditionFailure("Missing isolated model root") }
        return LyricModelStore(applicationSupport: root)
    }()
    #elseif DEBUG && targetEnvironment(simulator)
    private let store: LyricModelStore = {
        if let root = DebugOfflineLyricsSample.launch?.root { return LyricModelStore(applicationSupport: root) }
        return LyricModelStore()
    }()
    #else
    private let store = LyricModelStore()
    #endif
    private var inspection: Task<URL?, Error>?
    @Published private var transfer: Task<URL, Error>?
    private var transferID = UUID()
    @Published private(set) var phase = Phase.idle
    @Published private var localModel = LyricModelStore.LocalModel.missing
    @Published private(set) var installedBytes: Int64?
    @Published private(set) var inUse = false
    @Published private(set) var checking = true
    @Published private(set) var failure: Failure?

    private init() {}

    fileprivate var manifest: LyricModelStore.Manifest? {
        guard let pin = LyricModelPin.current, !pin.version.isEmpty,
              pin.bytes > 0, pin.requiredBytes >= pin.bytes, pin.requiredBytes < .max else { return nil }
        return pin
    }

    var isAvailable: Bool { manifest != nil }
    var installed: Bool { localModel.verifiedFolder != nil }
    fileprivate var canReclaim: Bool { localModel == .otherVersion || localModel == .corrupt }
    var busy: Bool { transfer != nil || phase != .idle || inUse }

    func refresh() async {
        guard let manifest, !busy else { return }
        _ = try? await inspect(manifest)
    }

    /// Share the expensive local verification too. A corrupt copy is replaceable,
    /// but a failure to access local storage must not trigger a fresh download.
    private func inspect(_ pin: LyricModelStore.Manifest) async throws -> URL? {
        if let inspection { return try await inspection.value }
        checking = true
        let task = Task<URL?, Error> {
            defer { inspection = nil; checking = false }
            do {
                let local = try await store.localModel(pin)
                await record(local, pin: pin)
                if local == .corrupt {
                    if transfer == nil { failure = .verification }
                } else if installed || failure == .check {
                    failure = nil
                }
                return local.verifiedFolder
            } catch {
                await record(.missing, pin: pin)
                let problem: Failure = (error as? LyricModelStore.Failure) == .invalidManifest ? .unavailable : .check
                failure = problem
                throw problem
            }
        }
        inspection = task
        return try await task.value
    }

    private func record(_ local: LyricModelStore.LocalModel, pin: LyricModelStore.Manifest) async {
        if let url = local.verifiedFolder { installedBytes = await store.allocatedBytes(at: url, pin: pin) }
        else { installedBytes = nil }
        localModel = local
    }

    func requireModel(allowDownload: Bool) async throws -> URL {
        try Task.checkCancellation()
        guard let manifest else { throw Failure.unavailable }
        guard !inUse, phase != .removing else { throw Failure.busy }
        // Reserve the request before the first suspension. A second confirmation
        // joins it even if the first is still checking the installed files.
        if allowDownload, transfer == nil {
            transferID = UUID()
            transfer = Task { try await installIfNeeded(manifest, id: transferID) }
        }
        let url: URL
        if let transfer {
            let result = await transfer.result
            try Task.checkCancellation()
            url = try result.get()
        } else {
            let local = try await inspect(manifest)
            try Task.checkCancellation()
            guard let local else { throw failure == .verification ? Failure.verification : Failure.notInstalled }
            url = local
        }
        guard installed, phase != .removing else { throw Failure.notInstalled }
        return url
    }

    private func installIfNeeded(_ pin: LyricModelStore.Manifest, id: UUID) async throws -> URL {
        defer { transfer = nil; phase = .idle }
        try Task.checkCancellation()
        let local = try await inspect(pin)
        try Task.checkCancellation()
        if let local { return local }
        failure = nil
        phase = .downloading(0)
        let total = pin.bytes
        do {
            let url = try await store.install(pin) { received in
                Task { @MainActor in
                    guard self.transferID == id, case .downloading(let previous) = self.phase,
                          received > previous, received <= total else { return }
                    self.phase = received == total ? .installing : .downloading(received)
                }
            }
            // A cancellation racing the store's atomic publication cancels the
            // pending sync, not a model that has already been installed.
            await record(.verified(url), pin: pin)
            try Task.checkCancellation()
            return url
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            let problem = await installFailure(error)
            try Task.checkCancellation()
            failure = problem
            throw problem
        }
    }

    fileprivate func shortfall() async -> Int64? {
        guard let manifest else { return nil }
        return await store.shortfall(required: manifest.requiredBytes)
    }

    private func installFailure(_ error: Error) async -> Failure {
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC {
            return .space(await shortfall())
        }
        if let urlError = error as? URLError {
            return urlError.code == .notConnectedToInternet ? .offline : .download
        }
        switch error as? LyricModelStore.Failure {
        case .invalidManifest: return .unavailable
        case .busy: return .busy
        case .capacity: return .space(await shortfall())
        case .network, .response: return .download
        case .length, .checksum, .layout: return .verification
        default: return .installation
        }
    }

    /// Only an explicit Cancel stops the shared transfer. Cancelling a caller
    /// (e.g. when the song changes) must not cancel someone else's install.
    func cancel() { transfer?.cancel() }

    func beginUse() -> Bool {
        guard installed, !busy, !checking else { return false }
        inUse = true
        return true
    }

    func endUse() { inUse = false }

    fileprivate func remove() async {
        guard let manifest, !busy, !checking, installed || canReclaim else { return }
        phase = .removing
        failure = nil
        defer { phase = .idle }
        do {
            try await store.remove()
            await record(.missing, pin: manifest)
        } catch {
            _ = try? await inspect(manifest)
            if installed || canReclaim { failure = .removal }
        }
    }
}

private extension LyricModelStore {
    // Measure only the verified installed files, not the transport size or the
    // temporary space reservation. Don't claim a size when it can't be read.
    func allocatedBytes(at folder: URL, pin: Manifest) -> Int64? {
        var total: Int64 = 0
        for file in pin.files {
            let url = folder.appendingPathComponent(file.name)
            guard let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]),
                  let bytes = values.totalFileAllocatedSize ?? values.fileAllocatedSize else { return nil }
            total += Int64(bytes)
        }
        return total > 0 ? total : nil
    }

    func shortfall(required: Int64) -> Int64? {
        guard let free = try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              free >= 0, Int64(free) < required else { return nil }
        return required - Int64(free)
    }
}

// MARK: - Settings → Music

struct LyricModelControls: View {
    let offline: Bool
    @ObservedObject private var model = LyricModelController.shared
    @State private var showConsent = false
    @State private var showRemoval = false
    @AccessibilityFocusState private var focusedAction: Action?

    private enum Action: String {
        case primary = "lyric-model-action"
        case reclaim = "lyric-model-reclaim"
    }

    init(offline: Bool) { self.offline = offline }

    // The transport may report only a generic failure. Use the app’s existing
    // connectivity status; don't test reachability by making a second request.
    private var issue: LyricModelController.Failure? {
        offline && model.failure == .download ? .offline : model.failure
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Lyric Sync Model").font(.headline).accessibilityAddTraits(.isHeader)
                HStack(spacing: 12) {
                    Image(systemName: "waveform")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(WharfColor.accent)
                        .frame(width: 42, height: 42)
                        .background(WharfColor.dynamic(light: 0xE9F1FB, dark: 0x23354A), in: IconSlot.shape(42))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("HyperSync").font(.body.weight(.semibold))
                        status.font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 12)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("lyric-model-status")
                Divider()
                action
                if let pin = model.manifest { ModelCreditsLink(version: pin.version) }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 6)
            .wharfCard()
            Text("For noncommercial use only.")
                .font(.footnote)
                .foregroundStyle(WharfColor.mutedForeground)
                .padding(.horizontal, 16)
        }
        .task { await model.refresh() }
        .sheet(isPresented: $showConsent, onDismiss: { focusedAction = .primary }) {
            LyricModelConsent(forSong: false) {
                Task {
                    if (try? await model.requireModel(allowDownload: true)) != nil {
                        AccessibilityNotification.Announcement(String(localized: "Ready to Sync Lyrics")).post()
                    }
                }
            }
        }
        .confirmationDialog("Remove HyperSync?", isPresented: $showRemoval, titleVisibility: .visible) {
            Button("Remove Model", role: .destructive) { Task { await model.remove() } }
            Button("Cancel", role: .cancel) { focusedAction = model.canReclaim ? .reclaim : .primary }
        } message: {
            if let bytes = model.installedBytes {
                Text("This frees \(bytes, format: .byteCount(style: .file)). You can still use your synced lyrics offline. Download HyperSync again to sync more tracks.")
            } else {
                Text("You can still use your synced lyrics offline. Download HyperSync again to sync more tracks.")
            }
        }
        .onChange(of: model.busy) { _, busy in
            if busy { showRemoval = false }
        }
        .onChange(of: model.failure) { _, _ in
            if let issue { AccessibilityNotification.Announcement(issue.message).post() }
        }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .downloading(let bytes):
            Text("Downloading model…")
            if let total = model.manifest?.bytes {
                ProgressView(value: Double(bytes), total: Double(total)).accessibilityHidden(true)
                Text("\(bytes, format: .byteCount(style: .file, spellsOutZero: false)) of \(total, format: .byteCount(style: .file))")
                    .monospacedDigit()
            }
        case .installing: working("Installing model…")
        case .removing: working("Removing model…")
        case .idle:
            if model.inUse {
                working("Syncing lyrics…")
            } else if model.checking {
                working("Checking model…")
            } else {
                if let bytes = model.installedBytes {
                    Text("Installed · \(bytes, format: .byteCount(style: .file))").monospacedDigit()
                } else if model.installed {
                    Text("Installed")
                } else if model.failure == nil {
                    Text("Not Installed")
                }
                if let issue { Text(issue.message).foregroundStyle(WharfColor.error) }
            }
        }
    }

    private func working(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(title)
        }
    }

    @ViewBuilder private var action: some View {
        switch model.phase {
        case .downloading, .installing:
            rowButton("Cancel", label: model.phase == .installing ? "Cancel Installation" : "Cancel Model Download") {
                model.cancel()
            }
        case .idle where !model.inUse && !model.checking && model.failure != .unavailable:
            if model.failure == .check {
                rowButton("Try Again") { Task { await model.refresh() } }
            } else if model.installed {
                rowButton(model.failure == .removal ? "Try Again" : "Remove Model", role: .destructive) { showRemoval = true }
            } else {
                rowButton(downloadLabel) { showConsent = true }
                if model.canReclaim {
                    rowButton("Remove Model", role: .destructive, id: .reclaim) { showRemoval = true }
                }
            }
        default: EmptyView()
        }
    }

    private var downloadLabel: LocalizedStringKey {
        switch model.failure {
        case .verification: "Download Again"
        case .offline, .download, .space: "Try Again"
        default: "Download Model"
        }
    }

    @ViewBuilder private func rowButton(_ title: LocalizedStringKey, role: ButtonRole? = nil,
                                        label: LocalizedStringKey? = nil, id: Action = .primary,
                                        action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Text(title).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.wharfRowAction)
        .accessibilityLabel(Text(label ?? title))
        .accessibilityFocused($focusedAction, equals: id)
        .accessibilityIdentifier(id.rawValue)
        Divider()
    }
}

// MARK: - First-use consent and offline notices

struct LyricModelConsent: View {
    let forSong: Bool
    let confirm: () -> Void
    @ObservedObject private var model = LyricModelController.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @State private var shortfall: Int64?
    @State private var accepted = false

    init(forSong: Bool, confirm: @escaping () -> Void) {
        self.forSong = forSong
        self.confirm = confirm
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let pin = model.manifest {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Download HyperSync?").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            if forSong {
                                Text("HyperSync matches the words to the vocals on this device. Wharf saves the words and timing in the app. Syncing doesn’t upload your song or lyrics.")
                            } else {
                                Text("HyperSync matches lyrics to vocals on this device. To sync a track, choose Sync Lyrics in Now Playing.")
                            }
                        }
                        VStack(spacing: 0) {
                            Divider()
                            measurement("Download from GitHub", bytes: pin.bytes)
                            Divider()
                            measurement("Free space needed to install", bytes: pin.requiredBytes)
                            Divider()
                        }
                        if let shortfall {
                            Text(LyricModelController.Failure.space(shortfall).message).foregroundStyle(WharfColor.error)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            Text("For noncommercial use only.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                            ModelCreditsLink(version: pin.version, inline: true)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.isAvailable {
                    Button {
                        if shortfall != nil {
                            Task { shortfall = await model.shortfall() }
                        } else if !accepted {
                            accepted = true
                            dismiss()
                            confirm()
                        }
                    } label: {
                        if shortfall != nil { Text("Try Again") }
                        else if forSong { Text("Download and Sync") }
                        else { Text("Download Model") }
                    }
                    .buttonStyle(.wharfPrimary)
                    .accessibilityIdentifier("lyric-model-confirm")
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 10)
                    .background(NowPlayingPalette.surface(colorScheme))
                }
            }
            .background(NowPlayingPalette.surface(colorScheme))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents(dynamicTypeSize >= .xLarge ? [.large] : [.medium, .large])
        .task {
            guard model.isAvailable else { dismiss(); return }
            shortfall = await model.shortfall()
        }
    }

    private func measurement(_ label: LocalizedStringKey, bytes: Int64) -> some View {
        let amount = Text("\(Double(bytes) / 1_000_000, format: .number.precision(.fractionLength(1))) MB").monospacedDigit().foregroundStyle(WharfColor.mutedForeground)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(label).fixedSize()
                Spacer(minLength: 0)
                amount.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                amount
            }
        }
        .font(.subheadline)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ModelCreditsLink: View {
    let version: String
    var inline = false

    // Keep the bundled notice selectable (including its URLs) without turning
    // any of its contents into a web view or a remote request.
    private static let titleAndBody = LyricModelPin.credits.split(separator: "\n", maxSplits: 1)
    private static let paragraphs = titleAndBody.dropFirst().joined(separator: "").components(separatedBy: "\n\n")

    var body: some View {
        NavigationLink {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let title = Self.titleAndBody.first { Text(title).font(.headline) }
                    Text("Version \(version)").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                    ForEach(Self.paragraphs.indices, id: \.self) { index in
                        Text(verbatim: Self.paragraphs[index]).font(.footnote)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .navigationTitle("Model Credits and Licence")
            .navigationBarTitleDisplayMode(.inline)
        } label: {
            HStack(spacing: 8) {
                Text("Model Credits and Licence").fixedSize(horizontal: false, vertical: true)
                if !inline { Spacer(minLength: 0) }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(inline ? WharfColor.accent : WharfColor.mutedForeground)
                    .accessibilityHidden(true)
            }
            .font(inline ? .subheadline : .body)
            .foregroundStyle(inline ? WharfColor.accent : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("lyric-model-credits")
    }
}
