// Authentication adapted from Telisten (BSD-3-Clause). See LICENSE-Telisten.
import Foundation
import TelegramAPI
import MTProtoClientKit

extension TelegramService {
    public func sendCode(phoneNumber: String) async throws -> TelegramLoginStep {
        try await perform {
            let epoch = self.generation
            guard let credentials = self.credentials else { throw TelegramError.notConfigured }
            let number = phoneNumber.filter(\.isNumber)
            guard (8...15).contains(number.count) else { throw TelegramError.invalidPhoneNumber }
            self.phoneNumber = "+" + number
            for attempt in 0..<3 {
                do {
                    let api = try await self.connection(self.state.primaryDC).api
                    let response = try await api.auth.sendCode(phoneNumber: self.phoneNumber,
                        apiId: credentials.apiID, apiHash: credentials.apiHash, settings: TL.CodeSettings())
                    try self.check(epoch)
                    return try self.handleCode(response, epoch: epoch)
                } catch let error as MTProtoRPCError {
                    try self.check(epoch)
                    if error.message == "SESSION_PASSWORD_NEEDED" { return try await self.passwordStep() }
                    guard let dc = Self.migration(error.message), attempt < 2 else { throw error }
                    self.state.primaryDC = dc
                    try self.keychain.saveSnapshot(self.state)
                }
            }
            throw TelegramError.network
        }
    }

    public func submitCode(_ code: String) async throws -> TelegramLoginStep {
        try await perform {
            let epoch = self.generation
            let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty, !self.phoneCodeHash.isEmpty else { throw TelegramError.invalidCode }
            let api = try await self.connection(self.state.primaryDC).api
            do {
                let result = try await api.auth.signIn(phoneNumber: self.phoneNumber, phoneCodeHash: self.phoneCodeHash,
                    phoneCode: self.emailCode ? nil : code,
                    emailVerification: self.emailCode ? .emailVerificationCode(TL.EmailVerificationCode(code: code)) : nil)
                try self.check(epoch)
                return .signedIn(try self.accept(result, epoch: epoch))
            } catch let error as MTProtoRPCError where error.message == "SESSION_PASSWORD_NEEDED" {
                try self.check(epoch)
                return try await self.passwordStep()
            }
        }
    }

    /// Asks Telegram for the code again with the current phone_code_hash; it
    /// answers with the next delivery. Once the hash is gone, start over.
    public func resendCode() async throws -> TelegramLoginStep {
        try await perform {
            let epoch = self.generation
            guard !self.phoneNumber.isEmpty, !self.phoneCodeHash.isEmpty else { throw TelegramError.codeExpired }
            let api = try await self.connection(self.state.primaryDC).api
            let response = try await api.auth.resendCode(phoneNumber: self.phoneNumber, phoneCodeHash: self.phoneCodeHash)
            try self.check(epoch)
            return try self.handleCode(response, epoch: epoch)
        }
    }

    public func submitPassword(_ password: String) async throws -> TelegramLoginStep {
        try await perform {
            let epoch = self.generation
            let api = try await self.connection(self.state.primaryDC).api
            let configuration = try await api.account.getPassword()
            try self.check(epoch)
            let proof = try TelegramSRP.proof(password: password, configuration: configuration)
            let result = try await api.auth.checkPassword(password: proof)
            try self.check(epoch)
            return .signedIn(try self.accept(result, epoch: epoch))
        }
    }

    func passwordStep() async throws -> TelegramLoginStep {
        let epoch = generation
        let api = try await connection(state.primaryDC).api
        let challenge = try await api.account.getPassword()
        try check(epoch)
        return .password(hint: challenge.hint ?? "")
    }

    func handleCode(_ response: TL.Auth.SentCodeType, epoch: UInt64) throws -> TelegramLoginStep {
        switch response {
        case let .sentCode(value):
            phoneCodeHash = value.phoneCodeHash
            if case .sentCodeTypeEmailCode = value.type { emailCode = true } else { emailCode = false }
            return try Self.codeStep(value, maskedPhone: "…" + phoneNumber.suffix(3))
        case let .sentCodeSuccess(value): return .signedIn(try accept(value.authorization, epoch: epoch))
        case .sentCodePaymentRequired: throw TelegramError.unsupportedLoginMethod
        }
    }

    /// The code screen for one `auth.sentCode`: where it went, its length, and
    /// whether Telegram offers a resend (only with a next_type).
    static func codeStep(_ value: TL.Auth.SentCode, maskedPhone masked: String) throws -> TelegramLoginStep {
        let resend = value.nextType.map { TelegramCodeResend(next: delivery($0), after: value.timeout.map(Int.init)) }
        switch value.type {
        case let .sentCodeTypeApp(c): return .code(hint: "Enter the code sent to your Telegram app.", length: Int(c.length), delivery: .app, resend: resend)
        case let .sentCodeTypeSms(c): return .code(hint: "Enter the code sent by text message to \(masked).", length: Int(c.length), delivery: .sms, resend: resend)
        case let .sentCodeTypeCall(c): return .code(hint: "Enter the code from the call to \(masked).", length: Int(c.length), delivery: .call, resend: resend)
        case let .sentCodeTypeEmailCode(c): return .code(hint: "Enter the code sent to \(c.emailPattern).", length: Int(c.length), delivery: .email, resend: resend)
        case .sentCodeTypeSetUpEmailRequired, .sentCodeTypeFirebaseSms: throw TelegramError.unsupportedLoginMethod
        default: return .code(hint: "Enter your Telegram sign-in code.", length: nil, resend: resend)
        }
    }

    static func delivery(_ type: TL.Auth.CodeTypeType) -> TelegramCodeDelivery {
        switch type {
        case .codeTypeSms: .sms
        case .codeTypeCall: .call
        case .codeTypeFlashCall: .flashCall
        case .codeTypeMissedCall: .missedCall
        case .codeTypeFragmentSms: .fragmentSMS
        }
    }

    func account(_ type: TL.UserType) throws -> TelegramAccount {
        guard case let .user(user) = type else { throw TelegramError.notSignedIn }
        let name = [user.firstName, user.lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return TelegramAccount(userID: user.id, displayName: name.isEmpty ? (user.username ?? "Telegram") : name,
            username: user.username, phoneNumber: user.phone)
    }

    func accept(_ authorization: TL.Auth.AuthorizationType, epoch: UInt64) throws -> TelegramAccount {
        guard case let .authorization(value) = authorization else { throw TelegramError.signUpRequired }
        guard keychain.session(state.primaryDC) != nil else { throw TelegramError.sessionPersistenceFailed }
        let result = try account(value.user)
        try persistAccount(result, epoch: epoch)
        authorized.insert(state.primaryDC)
        phoneNumber = ""; phoneCodeHash = ""
        return result
    }
}
