import Foundation
import Testing
@testable import Wharf

/// Runs when the build embeds an identity, or when the runner sets
/// WHARF_REQUIRE_TELEGRAM_IDENTITY=1 so a missing one fails instead of skipping.
/// It never prints the identity, even on failure.
struct TelegramIdentityTests {
    static let required = ProcessInfo.processInfo.environment["WHARF_REQUIRE_TELEGRAM_IDENTITY"] == "1"

    @Test(.enabled(if: required || TelegramAppIdentity.isPresent))
    func embeddedIdentityIsUsable() throws {
        let embedded = TelegramCredentialProvider.embeddedCredentials()
        let embeddedUsable = embedded.map { $0.apiID > 0 } ?? false
        #expect(embeddedUsable, "The build has no valid embedded Telegram identity")
        let resolved = try? TelegramCredentialProvider.credentials()
        let resolvedUsable = resolved.map { $0.apiID > 0 } ?? false
        #expect(resolvedUsable, "credentials() did not return a Telegram identity")
    }
}
