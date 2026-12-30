import SwiftUI
import WharfTelegram

/// A foreground command belongs to a single accepted file listing. Its transient
/// title and progress never go into transfer history, notifications or defaults.
@MainActor @Observable final class TelegramCacheAction {
    static let foregroundWarning = String(localized: "Leaving this chat, switching apps, refreshing or searching cancels caching.")

    private var request: TelegramMusicSave?
    private var bytes: (written: Int64, total: Int64)?
    private var job: Task<Void, Never>?
    private var notice: UUID?
    private(set) var problem: String?
    private(set) var offerStorage = false
    private(set) var off = false
    var busy: Bool { job != nil }
    var file: FileRef? { request?.file }

    func matches(_ file: FileRef, in model: AppModel) -> Bool {
        guard let request, request.file.matchesMusicItem(file), request.isCurrent(in: model) else { return false }
        return busy || request.isCached(in: model)
    }

    func start(_ song: TelegramMusicSave, in model: AppModel, protected: @escaping @MainActor () -> Void) {
        guard job == nil, song.isCurrent(in: model) else { return }
        reset()
        do {
            if try song.keepCachedCopy(in: model) {
                AccessibilityNotification.Announcement(String(localized: "Ready to Play Offline")).post()
                return
            }
        } catch {
            fail(error, in: model, bytes: song.file.size)
            return
        }
        guard model.offlinePlayback.limitBytes > 0 else { fail(OfflinePlaybackStoreError.disabled, in: model); return }
        guard !model.offline else { fail(TelegramError.network, in: model); return }
        let id = UUID()
        notice = id
        request = song
        job = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await song.save(in: model) { [weak self] written, total in
                    guard let self, self.notice == id, self.busy, !Task.isCancelled,
                          total > 0, written >= 0, written <= total else { return }
                    self.bytes = (written, total)
                }
                guard self.notice == id else { return }
                self.job = nil
                guard !Task.isCancelled, song.isCurrent(in: model), song.isCached(in: model) else {
                    self.reset(); return
                }
                AccessibilityNotification.Announcement(String(localized: "Ready to Play Offline")).post()
                try? await Task.sleep(for: .seconds(3))
                if self.notice == id { self.reset() }
            } catch {
                guard self.notice == id else { return }
                self.reset()
                guard !Task.isCancelled, !(error is CancellationError),
                      (error as? OfflinePlaybackStoreError) != .cancelled,
                      model.telegramBrowseSession(song.file.location) == song.session else { return }
                if (error as? TelegramError) == .protectedContent { protected() }
                self.fail(error, in: model, bytes: song.file.size)
            }
        }
    }

    func reset() {
        notice = nil
        job?.cancel()
        job = nil
        request = nil
        bytes = nil
        dismissProblem()
    }

    func dismissProblem() { problem = nil; offerStorage = false; off = false }

    func cancel() {
        guard busy else { return }
        reset()
        AccessibilityNotification.Announcement(String(localized: "Canceled")).post()
    }

    private func fail(_ error: Error, in model: AppModel, bytes: Int64? = nil) {
        let store = model.offlinePlayback
        let limit = store.limitBytes
        switch error as? OfflinePlaybackStoreError {
        case .disabled:
            off = true
            offerStorage = true
            problem = String(localized: "Choose a limit in Storage before you cache a track.")
        case .exceedsLimit:
            offerStorage = PlaybackCacheLimit.choices.contains { $0 > limit && $0 >= (bytes ?? 0) }
            problem = String(localized: "This track is larger than your \(PlaybackCacheLimit.formattedBytes(limit)) music cache limit.")
                + (offerStorage ? " " + String(localized: "Choose a larger limit in Storage.") : "")
        case let .some(reason) where reason == .insufficientRoom || reason == .insufficientSpace:
            let recovery = Self.spaceRecovery(reason, store: store, bytes: bytes)
            problem = recovery.message
            offerStorage = recovery.offerStorage
        case .invalidPayload:
            problem = String(localized: "Wharf couldn’t verify the saved audio. Try again from the original chat.")
        default:
            switch error as? TelegramError {
            case .protectedContent: problem = String(localized: "Telegram doesn’t allow this file to be copied from this chat.")
            case .mediaUnavailable: problem = String(localized: "This track has changed. Open the original chat and choose it again.")
            case .network: problem = String(localized: "Connect to a network, then try again.")
            case .some: problem = String(localized: "Wharf couldn’t check whether you can save this track. Try again from the original chat.")
            case nil: problem = String(localized: "Choose the track again in the original chat.")
            }
        }
    }

    static func spaceRecovery(_ error: OfflinePlaybackStoreError, store: OfflinePlaybackStore, bytes: Int64?) -> (message: String, offerStorage: Bool) {
        if error == .insufficientSpace {
            return (String(localized: "Free up space on this device, then try again."), false)
        }
        let canGrow = PlaybackCacheLimit.choices.contains { store.canFit(bytes ?? 0, raisingLimitTo: $0) }
        let message = switch (store.hasPinnedPlayback, canGrow) {
        case (true, true): String(localized: "Not enough room in Music Cache. Close the player or increase the cache limit in Settings, then try again.")
        case (true, false): String(localized: "Not enough room in Music Cache. Close the player, then try again.")
        case (false, true): String(localized: "Not enough room in Music Cache. Increase the cache limit in Settings, then try again.")
        case (false, false): String(localized: "Not enough room in Music Cache. Try again later.")
        }
        return (message, canGrow)
    }

    var stage: LocalizedStringKey {
        guard let bytes else { return "Checking permission…" }
        return bytes.written == bytes.total ? "Checking track…" : "Caching…"
    }
    var progress: Double? {
        guard let bytes, bytes.written < bytes.total else { return nil }
        return Double(bytes.written) / Double(bytes.total)
    }
}

struct TelegramCacheStatus: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var phase
    let action: TelegramCacheAction
    let file: FileRef
    var compact = false

    var body: some View {
        if phase == .active, action.matches(file, in: model) {
            let title = MusicTitle.display(metadata: file.audio?.title, filename: file.name)
            HStack(spacing: 8) {
                if action.busy {
                    ProgressView(value: action.progress).progressViewStyle(.circular).controlSize(.small)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "checkmark").foregroundStyle(WharfColor.accent).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if compact { Text(verbatim: title).lineLimit(1).truncationMode(.middle) }
                    Text(action.busy ? action.stage : LocalizedStringKey("Ready to Play Offline"))
                        .foregroundStyle(WharfColor.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityValue(Text(verbatim: action.progress?.formatted(.percent) ?? ""))
                    if action.busy {
                        Text(verbatim: TelegramCacheAction.foregroundWarning)
                            .foregroundStyle(WharfColor.mutedForeground)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if action.busy {
                    Button { action.cancel() } label: {
                        Image(systemName: "xmark.circle").font(.title3)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel Transfer for \(title)")
                }
            }
            .font(.footnote)
            .padding(.bottom, compact ? 0 : 6)
            .privacySensitive()
        }
    }
}

struct TelegramCachePresentation: ViewModifier {
    let action: TelegramCacheAction
    @Environment(\.scenePhase) private var phase
    @State private var storage = false

    func body(content: Content) -> some View {
        content
            .onChange(of: phase) { _, value in if value == .background { action.reset() } }
            .onDisappear { action.reset() }
            .alert(action.off ? LocalizedStringKey("Music Cache Is Off") : LocalizedStringKey("Couldn’t Cache Track"), isPresented: Binding(
                get: { action.problem != nil }, set: { if !$0 { action.dismissProblem() } })) {
                if action.offerStorage {
                    Button("Open Storage") { storage = true }
                    Button("Cancel", role: .cancel) {}
                } else { Button("OK", role: .cancel) {} }
            } message: { Text(verbatim: action.problem ?? "") }
            .sheet(isPresented: $storage) {
                NavigationStack {
                    ScrollView { CachedMusicStorage(placement: .shortcut).wharfCard().padding(20) }
                        .background(WharfColor.page)
                        .navigationTitle("Storage")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { storage = false } } }
                }
            }
    }
}
