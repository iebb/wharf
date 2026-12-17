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
        #expect(FileText.change(EngineFailure(code: "offline", message: "", data: nil), fallback: fallback) == fallback)
    }

    @Test func lapsedFolderAccessIsNotAReadOnlyLocation() {
        let lapsed = EngineFailure(code: "denied", message: FileText.accessNeeded, data: nil)
        #expect(!FileText.isRefused(lapsed))
        #expect(FileText.change(lapsed, fallback: fallback) == fallback)
    }

    @Test func failedTransferSaysReadOnlyOnlyForARefusedWrite() {
        let reason = "You don't have permission to open this folder."
        #expect(FileText.transferFailure(code: "denied", message: reason, toTelegram: false) == "This location is read-only.")
        // Refused before anything was written (opening or reading either side).
        #expect(FileText.transferFailure(code: "access-denied", message: reason, toTelegram: false) == "Wharf couldn’t access the file or folder.")
        #expect(FileText.transferFailure(code: "timeout", message: "The server didn't respond.", toTelegram: false) == "The server didn't respond.")
        #expect(FileText.transferFailure(code: "other", message: "", toTelegram: false) == nil)
        // A Telegram chat that refuses the file keeps Telegram's reason.
        let chat = "You don't have permission to send files to this chat."
        #expect(FileText.transferFailure(code: "denied", message: chat, toTelegram: true) == chat)
    }

    @Test func knownTransferFailuresDoNotFallBackToUntrustedHistory() {
        let path = "/private/var/containers/example.txt"
        let interrupted = "Wharf closed before the result was confirmed. Check both locations before retrying."
        #expect(FileText.transferFailure(code: "interrupted", message: interrupted, toTelegram: false, moving: true) == interrupted)
        #expect(FileText.transferFailure(code: "interrupted", message: path, toTelegram: false, moving: true) == "Check both folders before trying again.")
        #expect(FileText.downloadFailure(code: "download-unconfirmed", message: path) ==
                "Wharf couldn’t confirm the local copy. Check the destination before retrying.")
        #expect(FileText.transferFailure(code: "protected", message: path, toTelegram: false) ==
                "Telegram doesn't allow this file to be copied from this chat.")
    }

    @Test func failedChangeAlertsNameTheAction() {
        #expect(FileText.Change.createFolder.failureTitle == "Couldn't Create Folder")
        #expect(FileText.Change.rename("Notes.txt").failureTitle == "Couldn't Rename “Notes.txt”")
        #expect(FileText.Change.delete("Notes.txt").failureTitle == "Couldn't Delete “Notes.txt”")
        #expect(FileText.Change.copy("Notes.txt").failureTitle == "Couldn't Copy “Notes.txt”")
        #expect(FileText.Change.deleteItems(3).failureTitle == "Couldn't Delete 3 Items")
    }
}
