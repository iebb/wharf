import OSLog
import SwiftUI
import WharfTelegram

/// Add Connection → Telegram, and Edit Connection for a Telegram account.
/// A signed-in connection shows its settings; otherwise the sign-in steps.
struct TelegramConnectionView: View {
    @EnvironmentObject private var model: AppModel
    var existing: Connection?
    @State private var checked = false
    @State private var signedIn: TelegramAccount?

    var body: some View {
        Group {
            if let existing, checked, let signedIn {
                TelegramSettingsView(connection: existing, account: signedIn)
            } else if existing == nil || checked {
                TelegramPhoneStep(existing: existing)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            guard let existing, !checked else { return }
            signedIn = await model.telegramAccount(existing)
            checked = true
        }
    }
}

// MARK: - Sign-in flow

/// One sign-in attempt. A new connection's UUID owns the session Keychain
/// items from the first request; an abandoned attempt removes them.
@MainActor
final class TelegramSignInFlow: ObservableObject {
    let connectionID: UUID
    let isNew: Bool
    @Published var service: TelegramService?
    @Published var codeHint = ""
    @Published var codeLength: Int?
    @Published var codeDelivery = TelegramCodeDelivery.other
    /// Telegram's offer to send the code another way, and when it may be asked.
    @Published var resend: TelegramCodeResend?
    @Published var resendAt: Date?
    /// Shown on the phone step after the code screen closes because the code expired.
    @Published var restartNotice: String?
    @Published var passwordHint = ""
    private static let log = Logger(subsystem: "ad.neko.wharf", category: "telegram-sign-in")
    @Published var showCode = false
    @Published var showPassword = false
    @Published var notConfigured = false
    nonisolated(unsafe) var succeeded = false

    init(existing: Connection?) {
        connectionID = existing?.id ?? UUID()
        isNew = existing == nil
    }

    deinit {
        guard isNew, !succeeded else { return }
        let id = connectionID.uuidString
        Task {
            let registry = TelegramProviderRegistry.shared
            let service = await registry.service(connectionID: id)
            await registry.remove(connectionID: id)
            try? await service.logOut()
        }
    }

    func prepare() async -> TelegramProblem? {
        do {
            service = try await TelegramProviderRegistry.shared.service(for: connectionID)
            notConfigured = false
            return nil
        } catch {
            let problem = TelegramProblem.from(error)
            notConfigured = problem.kind == .notConfigured
            return problem
        }
    }

    func apply(_ step: TelegramLoginStep) -> TelegramAccount? {
        switch step {
        case .code(let hint, let length, let delivery, let resend):
            codeHint = hint; codeLength = length; codeDelivery = delivery; showCode = true
            self.resend = resend
            resendAt = resend?.after.map { Date().addingTimeInterval(TimeInterval($0)) }
            Self.log.info("Code sent; next delivery \(resend?.next.rawValue ?? "none", privacy: .public), wait \(resend?.after ?? 0, privacy: .public) s")
        case .password(let hint):
            passwordHint = hint; showPassword = true
        case .signedIn(let account):
            return account
        }
        return nil
    }
}

/// Inline sign-in error text: cause from the mapped problem, never service text.
enum TelegramSignInText {
    static func message(_ error: Error, step: Step) -> String {
        if let telegram = error as? TelegramError {
            switch telegram {
            case .invalidPhoneNumber: return String(localized: "Check your phone number and country code.")
            case .invalidCode: return String(localized: "That code isn't correct. Try again.")
            case .codeExpired: return String(localized: "That code has expired. Request a new one.")
            case .resendUnavailable: return String(localized: "Telegram can't send this code another way.")
            case .invalidPassword: return String(localized: "That password isn't correct. Try again.")
            case .signUpRequired: return String(localized: "Create this account in Telegram first.")
            case .unsupportedLoginMethod: return String(localized: "Complete sign-in in Telegram, then try again.")
            case .sessionPersistenceFailed: return String(localized: "The Telegram session couldn't be saved in Keychain.")
            default: break
            }
        }
        let problem = TelegramProblem.from(error)
        if problem.kind == .other {
            return step == .phone ? String(localized: "Couldn't connect to Telegram. Try again.") : problem.message()
        }
        return problem.message()
    }

    enum Step { case phone, code, password }

    /// A wait in words for VoiceOver ("42 seconds", "1 minute, 42 seconds"),
    /// where the screen shows clock digits ("0:42").
    static func spokenDuration(_ seconds: TimeInterval, locale: Locale = .autoupdatingCurrent) -> String {
        let value = max(0, seconds.rounded(.up))
        return Duration.seconds(value).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale))
    }

    /// What VoiceOver says for a "Try Again in 0:42" button: "Try again in 42 seconds".
    static func spokenRetry(_ seconds: TimeInterval, locale: Locale = .autoupdatingCurrent) -> String {
        String(localized: "Try again in \(spokenDuration(seconds, locale: locale))")
    }

    /// The inline error shown for `error`, with its wait in words, when
    /// Telegram is limiting requests; nil for any other error.
    static func spoken(_ error: Error, shown: String, now: Date = Date()) -> Spoken? {
        guard let until = TelegramProblem.from(error, now: now).waitUntil else { return nil }
        return Spoken(shown: shown, spoken: String(localized: "Telegram is limiting requests. Try again in \(spokenDuration(until.timeIntervalSince(now)))."))
    }

    /// Words for one inline error; ignored once a different error is shown.
    struct Spoken: Equatable {
        let shown: String
        let spoken: String

        func text(for shownText: String) -> String? { shownText == shown ? spoken : nil }
    }

    /// Shown in place of Resend Code when Telegram offers no other delivery.
    static func noResendNote(delivery: TelegramCodeDelivery) -> [String] {
        var lines = [String(localized: "Telegram can't send this code another way.")]
        if delivery == .app { lines.append(String(localized: "Open Telegram on a device where you're signed in to find it.")) }
        return lines
    }
}

private struct TelegramPrimaryButton: View {
    let title: String
    /// Read instead of `title` while it shows a countdown.
    var spokenTitle: String? = nil
    var disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
        }
        .buttonStyle(.wharfPrimary)
        .disabled(disabled)
        .accessibilityLabel(Text(spokenTitle ?? title))
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

/// Announced when it appears or changes (spec §4.6); `spoken` replaces
/// clock digits with words for VoiceOver.
private struct TelegramInlineError: View {
    let text: String
    var spoken: String? = nil

    var body: some View {
        Label(text, systemImage: "exclamationmark.circle")
            .font(.footnote)
            .foregroundStyle(WharfColor.error)
            .accessibilityLabel(Text(spoken ?? text))
            .task(id: text) { AccessibilityNotification.Announcement(spoken ?? text).post() }
    }
}

/// Counts down a service wait. The inline error announces the wait; this
/// announces when it is over.
private struct WaitCountdown<Content: View>: View {
    let until: Date?
    @ViewBuilder let content: (_ remaining: TimeInterval?) -> Content

    var body: some View {
        if let until {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = until.timeIntervalSince(context.date)
                content(remaining > 0 ? remaining : nil)
            }
            .task(id: until) {
                let delay = until.timeIntervalSinceNow
                guard delay > 0 else { return }
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled { UIAccessibility.post(notification: .announcement, argument: String(localized: "You can try again now.")) }
            }
        } else {
            content(nil)
        }
    }
}

struct TelegramPhoneStep: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var existing: Connection?
    @StateObject private var flow: TelegramSignInFlow
    @State private var country = CountryCodes.defaultCountry()
    @State private var phone = ""
    @State private var busy = false
    @State private var errorText: String?
    @State private var spokenError: TelegramSignInText.Spoken?
    @State private var waitUntil: Date?
    @State private var showSetup = false

    init(existing: Connection?) {
        self.existing = existing
        _flow = StateObject(wrappedValue: TelegramSignInFlow(existing: existing))
    }

    private var national: String { phone.filter(\.isNumber) }
    private var fullNumber: String { "+" + country.dialCode + national }
    private var plausible: Bool { national.count >= 4 && (8...15).contains(country.dialCode.count + national.count) }

    var body: some View {
        Form {
            Section {
            } footer: {
                Text("Wharf is an independent app that uses the Telegram API. It is not affiliated with Telegram.")
                    .foregroundStyle(WharfColor.mutedForeground)
            }
            Section {
                Text("Use your Telegram account to browse photos and files in your chats.")
                NavigationLink {
                    CountryPicker(selection: $country)
                } label: {
                    LabeledContent {
                        // The flag is decoration; VoiceOver reads the name and code.
                        HStack(spacing: 4) {
                            Text(verbatim: country.flag).accessibilityHidden(true)
                            Text(verbatim: "\(country.name) +\(country.dialCode)")
                                .foregroundStyle(WharfColor.mutedForeground)
                        }
                    } label: {
                        Text("Country or Region")
                    }
                }
                TextField("Phone Number", text: $phone)
                    .accessibilityLabel("Phone Number")
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .accessibilityIdentifier("telegram.phone")
                    .onChange(of: phone) { _, value in pasted(value) }
                if let errorText = errorText ?? flow.restartNotice { TelegramInlineError(text: errorText, spoken: spokenError?.text(for: errorText)) }
                #if DEBUG
                if flow.notConfigured { Button("Development Setup") { showSetup = true } }
                #endif
            }
        }
        .disabled(busy)
        .navigationTitle("Sign In to Telegram")
        .navigationBarTitleDisplayMode(.inline)
        .frame(idealWidth: 540)
        .safeAreaInset(edge: .bottom) {
            WaitCountdown(until: waitUntil) { remaining in
                TelegramPrimaryButton(title: busy ? String(localized: "Connecting…") : (remaining.map { String(localized: "Try Again in \(TelegramText.countdown($0))") } ?? String(localized: "Continue")),
                                      spokenTitle: busy ? nil : remaining.map { TelegramSignInText.spokenRetry($0) },
                                      disabled: busy || remaining != nil || !plausible || flow.service == nil) {
                    Task { await send() }
                }
            }
        }
        .toolbar {
            if existing != nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
            }
        }
        .interactiveDismissDisabled(busy)
        .task { await prepare() }
        .navigationDestination(isPresented: $flow.showCode) {
            TelegramCodeStep(flow: flow, phone: fullNumber, finish: finish)
        }
        .navigationDestination(isPresented: Binding(get: { flow.showPassword && !flow.showCode }, set: { if !$0 { flow.showPassword = false } })) {
            TelegramPasswordStep(flow: flow, finish: finish)
        }
        #if DEBUG
        .sheet(isPresented: $showSetup) { TelegramDevelopmentSetupView(onConfigured: { Task { await prepare() } }) }
        #endif
    }

    private func prepare() async {
        if let problem = await flow.prepare() {
            errorText = problem.kind == .notConfigured ? problem.message() : TelegramSignInText.message(TelegramError.network, step: .phone)
        } else {
            errorText = nil
        }
    }

    /// A pasted full international number sets the country.
    private func pasted(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("+"), let match = CountryCodes.match(trimmed.filter(\.isNumber), preferring: country) else { return }
        country = match
        phone = String(trimmed.filter(\.isNumber).dropFirst(match.dialCode.count))
    }

    private func send() async {
        guard let service = flow.service, !busy else { return }
        guard !national.isEmpty else { errorText = String(localized: "Enter your phone number."); return }
        busy = true; errorText = nil; flow.restartNotice = nil
        defer { busy = false }
        do {
            let step = try await service.sendCode(phoneNumber: fullNumber)
            if let account = flow.apply(step) { finish(account) }
        } catch {
            waitUntil = TelegramProblem.from(error).waitUntil
            let text = TelegramSignInText.message(error, step: .phone)
            errorText = text
            spokenError = TelegramSignInText.spoken(error, shown: text)
        }
    }

    private func finish(_ account: TelegramAccount) {
        do {
            try model.saveTelegramConnection(id: flow.connectionID, account: account, name: existing?.name ?? "Telegram")
            flow.succeeded = true
            // A new connection: Add Connection closes and opens the location.
            if existing != nil { dismiss() }
        } catch {
            errorText = String(localized: "The Telegram session couldn't be saved in Keychain.")
        }
    }
}

struct TelegramCodeStep: View {
    @ObservedObject var flow: TelegramSignInFlow
    let phone: String
    let finish: (TelegramAccount) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .title) private var codeKerning: CGFloat = 8
    @State private var code = ""
    @State private var busy = false
    @State private var errorText: String?
    @State private var spokenError: TelegramSignInText.Spoken?
    @State private var waitUntil: Date?
    @FocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                Text(flow.codeHint.isEmpty ? String(localized: "Enter your Telegram sign-in code.") : flow.codeHint)
                    .font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                TextField("Code", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.system(.title, design: .monospaced).monospacedDigit())
                    .kerning(codeKerning)
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 56)
                    .background(colorScheme == .dark ? Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255) : Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF7 / 255), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .focused($focused)
                    .accessibilityLabel("Code")
                    .onChange(of: code) { _, value in
                        if let length = flow.codeLength, value.filter(\.isNumber).count == length, !busy { Task { await submit() } }
                    }
                if let errorText { TelegramInlineError(text: errorText, spoken: spokenError?.text(for: errorText)) }
                if flow.resend != nil {
                    resendButton
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(TelegramSignInText.noResendNote(delivery: flow.codeDelivery), id: \.self) { Text($0) }
                    }
                    .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("telegram.no-resend")
                }
                Button("Change Phone Number") { dismiss() }
            }
        }
        .disabled(busy)
        .navigationTitle("Enter Code")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            WaitCountdown(until: waitUntil) { remaining in
                TelegramPrimaryButton(title: busy ? String(localized: "Checking Code…") : (remaining.map { String(localized: "Try Again in \(TelegramText.countdown($0))") } ?? String(localized: "Continue")),
                                      spokenTitle: busy ? nil : remaining.map { TelegramSignInText.spokenRetry($0) },
                                      disabled: busy || remaining != nil || code.trimmingCharacters(in: .whitespaces).isEmpty) {
                    Task { await submit() }
                }
            }
        }
        .navigationDestination(isPresented: $flow.showPassword) { TelegramPasswordStep(flow: flow, finish: finish) }
        .onAppear { focused = true }
        .onDisappear { if !flow.showPassword { code = "" } }
    }

    /// Disabled with a countdown until Telegram's timeout, or a flood wait, ends.
    private var resendButton: some View {
        let until = [flow.resendAt, waitUntil].compactMap { $0 }.max()
        return TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = until.map { $0.timeIntervalSince(context.date) } ?? 0
            Button(remaining > 0 ? String(localized: "Resend Code in \(TelegramText.countdown(remaining))") : String(localized: "Resend Code")) {
                Task { await resend() }
            }
            .disabled(busy || remaining > 0)
            .accessibilityIdentifier("telegram.resend")
        }
    }

    private func submit() async {
        guard let service = flow.service, !busy else { return }
        busy = true; errorText = nil
        defer { busy = false }
        do {
            let step = try await service.submitCode(code)
            if let account = flow.apply(step) { code = ""; finish(account) }
        } catch {
            // Keep the typed code so it can be corrected.
            waitUntil = TelegramProblem.from(error).waitUntil
            let text = TelegramSignInText.message(error, step: .code)
            errorText = text
            spokenError = TelegramSignInText.spoken(error, shown: text)
            focused = true
        }
    }

    /// One resend per tap; an expired code goes back to the phone step to start over.
    private func resend() async {
        guard let service = flow.service, !busy else { return }
        busy = true; errorText = nil
        defer { busy = false }
        do {
            let step = try await service.resendCode()
            code = ""
            if let account = flow.apply(step) { finish(account) }
        } catch TelegramError.codeExpired {
            flow.resend = nil
            flow.restartNotice = TelegramSignInText.message(TelegramError.codeExpired, step: .code)
            dismiss()
        } catch TelegramError.resendUnavailable {
            // The note replaces the button; no separate error.
            flow.resend = nil
        } catch {
            waitUntil = TelegramProblem.from(error).waitUntil
            let text = TelegramSignInText.message(error, step: .code)
            errorText = text
            spokenError = TelegramSignInText.spoken(error, shown: text)
        }
    }
}

struct TelegramPasswordStep: View {
    @ObservedObject var flow: TelegramSignInFlow
    let finish: (TelegramAccount) -> Void
    @State private var password = ""
    @State private var reveal = false
    @State private var busy = false
    @State private var errorText: String?
    @State private var spokenError: TelegramSignInText.Spoken?
    @State private var waitUntil: Date?

    var body: some View {
        Form {
            Section {
                Text("Enter your Telegram two-step verification password.").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                Group {
                    if reveal {
                        TextField("Two-Step Verification Password", text: $password)
                    } else {
                        SecureField("Two-Step Verification Password", text: $password)
                    }
                }
                .accessibilityLabel("Two-Step Verification Password")
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Button(reveal ? "Hide Password" : "Show Password") { reveal.toggle() }
                if !flow.passwordHint.isEmpty {
                    LabeledContent("Password Hint") { Text(verbatim: flow.passwordHint) }
                }
                if let errorText { TelegramInlineError(text: errorText, spoken: spokenError?.text(for: errorText)) }
            }
        }
        .disabled(busy)
        .navigationTitle("Enter Password")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            WaitCountdown(until: waitUntil) { remaining in
                TelegramPrimaryButton(title: busy ? String(localized: "Signing In…") : (remaining.map { String(localized: "Try Again in \(TelegramText.countdown($0))") } ?? String(localized: "Sign In")),
                                      spokenTitle: busy ? nil : remaining.map { TelegramSignInText.spokenRetry($0) },
                                      disabled: busy || remaining != nil || password.isEmpty) {
                    Task { await submit() }
                }
            }
        }
        .onDisappear { password = "" }
    }

    private func submit() async {
        guard let service = flow.service, !busy else { return }
        busy = true; errorText = nil
        defer { busy = false }
        do {
            let step = try await service.submitPassword(password)
            password = ""
            if let account = flow.apply(step) { finish(account) }
        } catch {
            waitUntil = TelegramProblem.from(error).waitUntil
            let text = TelegramSignInText.message(error, step: .password)
            errorText = text
            spokenError = TelegramSignInText.spoken(error, shown: text)
        }
    }
}

// MARK: - Settings

/// Locations and account settings confirm the same login, not just a reusable
/// connection UUID. A notice never needs a track title, path or chat name.
@MainActor
struct TelegramDeparture {
    let connection: Connection
    let removing: Bool
    let session: TelegramBrowseSession?

    init(_ connection: Connection, removing: Bool, in model: AppModel) {
        self.connection = connection
        self.removing = removing
        session = model.telegramBrowseSession(.connection(connection.id))
    }

    func isCurrent(in model: AppModel) -> Bool {
        connection.service == .telegram && model.connections.filter({ $0.id == connection.id }) == [connection]
            && !model.telegramCache.closing.contains(connection.id)
            && model.telegramBrowseSession(.connection(connection.id)) == session
    }

    var title: Text { removing ? Text("Remove “\(connection.name)”?") : Text("Sign Out of Telegram?") }
    var action: LocalizedStringKey { removing ? "Remove Connection" : "Sign Out" }

    func message(in model: AppModel) -> String {
        guard isCurrent(in: model) else { return "" }
        var sentences = [removing
            ? String(localized: "This removes the saved connection from Wharf.")
            : String(localized: "You'll need to sign in again to browse this account in Wharf.")]
        if PlayedMusicPolicy.manualAvailable,
           let owner = model.musicOwner(connection.id, create: false, refresh: false),
           model.offlinePlayback.entries.contains(where: { $0.mediaKind == .audio && $0.scope.hasPrefix(owner) }) {
            sentences.append(String(localized: "Wharf will remove this account’s cached tracks from this device."))
        }
        if model.localPlaylists.hasTracks(from: connection.id) {
            sentences.append(String(localized: "Your playlists will no longer include tracks from this account."))
        }
        sentences.append(String(localized: "Files you downloaded or copied elsewhere will stay there."))
        return sentences.joined(separator: " ")
    }
}

extension View {
    @MainActor func telegramDepartureDialog(_ request: Binding<TelegramDeparture?>, in model: AppModel,
                                            confirm: @escaping @MainActor (TelegramDeparture) async -> Void) -> some View {
        let presented = Binding(get: { request.wrappedValue?.isCurrent(in: model) == true },
                                set: { if !$0 { request.wrappedValue = nil } })
        return confirmationDialog(request.wrappedValue?.title ?? Text(""), isPresented: presented,
                                  titleVisibility: .visible, presenting: request.wrappedValue) { departure in
            Button(departure.action, role: .destructive) {
                Task { @MainActor in
                    guard departure.isCurrent(in: model) else { return }
                    await confirm(departure)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: { departure in
            Text(verbatim: departure.message(in: model))
        }
        .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramSessionChanged)) { note in
            if let id = note.object as? UUID, request.wrappedValue?.connection.id == id { request.wrappedValue = nil }
        }
    }
}

struct TelegramSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dismiss) private var dismiss
    let connection: Connection
    let account: TelegramAccount
    @State private var departure: TelegramDeparture?
    @State private var working = false
    @State private var failed = false

    private var phoneSuffix: String {
        let digits: String = (account.phoneNumber ?? "").filter { $0.isNumber }
        return String(digits.suffix(2))
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Name") { Text(verbatim: account.displayName) }
                if let username = account.username, !username.isEmpty { LabeledContent("Username") { Text(verbatim: "@" + username) } }
                if let masked = TelegramText.maskedPhone(account.phoneNumber) {
                    LabeledContent("Phone Number") { Text(verbatim: masked) }
                        .accessibilityValue(Text("Ends in \(phoneSuffix)"))
                }
            } header: {
                Text("Account")
            } footer: {
                Text("Wharf is an independent app that uses the Telegram API. It is not affiliated with Telegram.")
                    .foregroundStyle(WharfColor.mutedForeground)
            }
            Section {
                Button("Sign Out", role: .destructive) { confirm(removing: false) }
                    .disabled(model.localPlaylists.isRestoring || model.localPlaylists.isSaving)
            }
            Section {
                Button("Remove Connection", role: .destructive) { confirm(removing: true) }
                    .disabled(model.localPlaylists.isRestoring || model.localPlaylists.isSaving)
            }
        }
        .disabled(working)
        .navigationTitle(connection.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .telegramDepartureDialog($departure, in: model) { request in
            await signOut(removing: request.removing)
        }
        .alert("Couldn't Sign Out", isPresented: $failed) {
            Button("OK", role: .cancel) { }
        } message: { Text("Couldn't sign out of Telegram. Try again.") }
    }

    private func confirm(removing: Bool) {
        let request = TelegramDeparture(connection, removing: removing, in: model)
        guard request.isCurrent(in: model), request.session?.ownerID == account.userID else { dismiss(); return }
        departure = request
    }

    private func signOut(removing: Bool) async {
        working = true
        defer { working = false }
        viewer.forget(.connection(connection.id))
        do {
            try await model.signOutTelegram(connection, removing: removing)
            dismiss()
        } catch { failed = true }
    }
}

// MARK: - Country or region

struct Country: Hashable, Identifiable {
    let region: String
    let dialCode: String
    var id: String { region }
    var name: String { Locale.current.localizedString(forRegionCode: region) ?? region }
    var flag: String {
        region.unicodeScalars.compactMap { Unicode.Scalar(127397 + $0.value) }.map { String(Character($0)) }.joined()
    }
    var title: String { "\(flag) \(name) +\(dialCode)" }
}

enum CountryCodes {
    // ITU-T E.164 country calling codes. Shared codes list the region whose
    // numbering plan owns it first, so a pasted +1 or +7 picks it.
    private static let table = """
    US1 CA1 AG1 AI1 BB1 BM1 BS1 DM1 DO1 GD1 JM1 KN1 KY1 LC1 PR1 TT1 VC1 RU7 KZ7 \
    AD376 AE971 AF93 AL355 AM374 AO244 AR54 AT43 AU61 AW297 AZ994 BA387 BD880 BE32 BF226 BG359 BH973 BI257 BJ229 \
    BN673 BO591 BR55 BT975 BW267 BY375 BZ501 CD243 CF236 CG242 CH41 CI225 CL56 CM237 CN86 CO57 CR506 CU53 CV238 \
    CY357 CZ420 DE49 DJ253 DK45 DZ213 EC593 EE372 EG20 ER291 ES34 ET251 FI358 FJ679 FO298 FR33 GA241 GB44 GE995 \
    GH233 GI350 GL299 GM220 GN224 GQ240 GR30 GT502 GW245 GY592 HK852 HN504 HR385 HT509 HU36 ID62 IE353 IL972 IN91 \
    IQ964 IR98 IS354 IT39 JO962 JP81 KE254 KG996 KH855 KM269 KP850 KR82 KW965 LA856 LB961 LI423 LK94 LR231 LS266 \
    LT370 LU352 LV371 LY218 MA212 MC377 MD373 ME382 MG261 MK389 ML223 MM95 MN976 MO853 MR222 MT356 MU230 MV960 \
    MW265 MX52 MY60 MZ258 NA264 NE227 NG234 NI505 NL31 NO47 NP977 NZ64 OM968 PA507 PE51 PG675 PH63 PK92 PL48 PS970 \
    PT351 PY595 QA974 RE262 RO40 RS381 RW250 SA966 SB677 SC248 SD249 SE46 SG65 SI386 SK421 SL232 SM378 SN221 SO252 \
    SR597 SS211 SV503 SY963 SZ268 TD235 TG228 TH66 TJ992 TL670 TM993 TN216 TO676 TR90 TW886 TZ255 UA380 UG256 \
    UY598 UZ998 VE58 VN84 VU678 YE967 ZA27 ZM260 ZW263
    """

    static let all: [Country] = table.split(separator: " ").map { entry in
        Country(region: String(entry.prefix(2)), dialCode: String(entry.dropFirst(2)))
    }

    static func defaultCountry(region: String? = Locale.current.region?.identifier) -> Country {
        all.first { $0.region == region } ?? all[0]
    }

    /// Longest matching calling code for international digits; keeps the
    /// current choice when it shares the code (e.g. Canada for +1).
    static func match(_ digits: String, preferring current: Country? = nil) -> Country? {
        if let current, digits.hasPrefix(current.dialCode) {
            let longer = all.contains { $0.dialCode.count > current.dialCode.count && digits.hasPrefix($0.dialCode) }
            if !longer { return current }
        }
        return all.filter { digits.hasPrefix($0.dialCode) }.max { $0.dialCode.count < $1.dialCode.count }
    }
}

private struct CountryPicker: View {
    @Binding var selection: Country
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var countries: [Country] {
        CountryCodes.all
            .filter { query.isEmpty || $0.name.localizedStandardContains(query) || ("+" + $0.dialCode).contains(query) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        List(countries) { country in
            Button {
                selection = country
                dismiss()
            } label: {
                HStack {
                    HStack(spacing: 4) {
                        Text(verbatim: country.flag).accessibilityHidden(true)
                        Text(verbatim: country.name).foregroundStyle(Color.primary)
                    }
                    Spacer()
                    Text(verbatim: "+\(country.dialCode)").foregroundStyle(WharfColor.mutedForeground)
                    if country == selection { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
                }
            }
            .accessibilityAddTraits(country == selection ? [.isSelected] : [])
        }
        .navigationTitle("Country or Region")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query)
    }
}
