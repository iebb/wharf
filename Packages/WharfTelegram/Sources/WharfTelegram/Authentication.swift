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
            emailCode = false
            let masked = "…" + phoneNumber.suffix(3)
            switch value.type {
            case let .sentCodeTypeApp(c): return .code(hint: "Enter the code sent to your Telegram app.", length: Int(c.length))
            case let .sentCodeTypeSms(c): return .code(hint: "Enter the code sent by text message to \(masked).", length: Int(c.length))
            case let .sentCodeTypeCall(c): return .code(hint: "Enter the code from the call to \(masked).", length: Int(c.length))
            case let .sentCodeTypeEmailCode(c):
                emailCode = true
                return .code(hint: "Enter the code sent to \(c.emailPattern).", length: Int(c.length))
            case .sentCodeTypeSetUpEmailRequired, .sentCodeTypeFirebaseSms: throw TelegramError.unsupportedLoginMethod
            default: return .code(hint: "Enter your Telegram sign-in code.", length: nil)
            }
        case let .sentCodeSuccess(value): return .signedIn(try accept(value.authorization, epoch: epoch))
        case .sentCodePaymentRequired: throw TelegramError.unsupportedLoginMethod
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
