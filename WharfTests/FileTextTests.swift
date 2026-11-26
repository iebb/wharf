import Foundation
import Testing
@testable import Wharf

struct FileTextTests {
    private let fallback = "The folder couldn't be created. Check the name and your access to this location."

    @Test func refusedChangeSaysReadOnly() {
        // A read-only WebDAV share answers 403, which the engine reports as "denied".
        let refused = EngineFailure(code: "denied", message: "You don't have permission to open this folder.", data: nil)
        #expect(FileText.change(refused, fallback: fallback) == "This location is read-only.")
    }

    @Test func nameClashAndOtherFailures() {
        #expect(FileText.change(EngineFailure(code: "exists", message: "", data: nil), fallback: fallback) == "An item with that name already exists here.")
        #expect(FileText.change(EngineFailure(code: "timeout", message: "", data: nil), fallback: fallback) == fallback)
        #expect(FileText.change(CocoaError(.fileWriteUnknown), fallback: fallback) == fallback)
    }
}
