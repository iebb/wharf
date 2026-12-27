import SwiftUI
import Testing
@testable import Wharf

struct TransferStatusPresentationTests {
    @Test(arguments: [TransferKind.copy, .move, .download, .send, .exportPDF])
    func cancellationIsDistinctFromFailure(_ kind: TransferKind) {
        let canceled = kind.statusSymbol("canceled")
        #expect(canceled.name == "xmark.circle.fill")
        #expect(canceled.tone == .neutral)
        let failed = kind.statusSymbol("failed")
        #expect(failed.name == "exclamationmark.circle.fill")
        #expect(failed.tone == .failure)
    }

    @Test func clearFinishedShortensOnlyAtAccessibilitySizes() {
        #expect(TransferText.clearFinishedTitle(for: .large) == "Clear Finished")
        #expect(TransferText.clearFinishedTitle(for: .xxxLarge) == "Clear Finished")
        #expect(TransferText.clearFinishedTitle(for: .accessibility1) == "Clear")
        #expect(TransferText.clearFinishedTitle(for: .accessibility2) == "Clear")
        #expect(TransferText.clearFinishedTitle(for: .accessibility5) == "Clear")
    }
}
