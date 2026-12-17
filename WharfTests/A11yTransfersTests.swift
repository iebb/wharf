import Foundation
import SwiftUI
import Testing
@testable import Wharf

/// Accessibility pass: the Transfers row's text (copy §1, §2, §5) and the
/// File Conflict options (copy §3).
struct A11yTransfersTests {
    @Test func breadcrumbsNeverSayRoot() {
        #expect(TransferText.source(label: "On My iPad", directory: "", chat: nil) == "From: On My iPad")
        #expect(TransferText.source(label: "On My iPad", directory: "Harbour Videos", chat: nil) == "From: On My iPad › Harbour Videos")
        #expect(TransferText.destination(label: "Wharf Samples", directory: "", name: "Wharf Quick Start.pdf", chat: nil)
                == "To: Wharf Samples › Wharf Quick Start.pdf")
        #expect(TransferText.destination(label: "Wharf Samples", directory: "Guides", name: "Wharf Quick Start.pdf", chat: nil)
                == "To: Wharf Samples › Guides › Wharf Quick Start.pdf")
        #expect(TransferText.destination(label: "NAS", directory: "Photos/2026/Edits", name: "a.jpg", chat: nil)
                == "To: NAS › Photos › 2026 › Edits › a.jpg")
    }

    @Test func spokenBreadcrumbsUseCommas() {
        #expect(TransferText.source(label: "On My iPad", directory: "Harbour Videos", chat: nil, spoken: true)
                == "From: On My iPad, Harbour Videos")
        #expect(TransferText.destination(label: "Wharf Samples", directory: "Guides", name: "Wharf Quick Start.pdf", chat: nil, spoken: true)
                == "To: Wharf Samples, Guides, Wharf Quick Start.pdf")
        #expect(TransferText.source(label: "On My iPad", directory: "", chat: nil, spoken: true) == "From: On My iPad")
        // Telegram lines name the chat and read the same either way.
        #expect(TransferText.source(label: "Telegram", directory: "tg1-x", chat: "Harbour Crew", spoken: true) == "From Harbour Crew")
        #expect(TransferText.destination(label: "Telegram", directory: "tg1-x", name: "a.pdf", chat: "Saved Messages", spoken: true)
                == "To Saved Messages")
    }

    @Test func verbLinePerKind() {
        #expect(TransferKind.of(action: "copy", download: false, pdfExport: false, toTelegram: false) == .copy)
        #expect(TransferKind.of(action: "move", download: false, pdfExport: false, toTelegram: false) == .move)
        #expect(TransferKind.of(action: "copy", download: true, pdfExport: false, toTelegram: false) == .download)
        #expect(TransferKind.of(action: "copy", download: false, pdfExport: false, toTelegram: true) == .send)
        #expect(TransferKind.of(action: "copy", download: true, pdfExport: true, toTelegram: false) == .exportPDF)
        #expect([TransferKind.copy, .move, .download, .send, .exportPDF].map(\.verb)
                == ["Copy", "Move", "Download", "Send", "Export as PDF"])
    }

    @Test func statusNamesTheActivity() {
        #expect(TransferKind.copy.status("copying") == "Copying")
        #expect(TransferKind.move.status("moving") == "Moving")
        #expect(TransferKind.download.status("copying") == "Downloading")
        #expect(TransferKind.send.status("copying") == "Sending")
        #expect(TransferKind.exportPDF.status("copying") == "Exporting")
        #expect(TransferKind.send.status("completed") == "Sent")
        #expect(TransferKind.download.status("completed") == "Completed")
        for kind in [TransferKind.copy, .move, .download, .send, .exportPDF] {
            #expect(kind.status("waiting") == "Waiting")
            #expect(kind.status("canceled") == "Canceled")
            #expect(kind.status("failed") == "Failed")
        }
        #expect(TransferKind.copy.statusSymbol("failed").tone == .failure)
        #expect(TransferKind.copy.statusSymbol("canceled").tone == .failure)
        #expect(TransferKind.copy.statusSymbol("completed").tone == .success)
        #expect(TransferKind.download.statusSymbol("copying").name == "arrow.down.circle")
    }

    @Test func progressValueSpeaksPercentAndBytes() {
        let en = Locale(identifier: "en_US")
        #expect(TransferText.progressValue(bytes: 3_100_000, total: 7_400_000, locale: en)
                == "42%, \(FileText.bytes(3_100_000)) of \(FileText.bytes(7_400_000))")
        #expect(TransferText.progressValue(bytes: 3_100_000, total: nil, locale: en) == FileText.bytes(3_100_000))
        #expect(TransferText.progressValue(bytes: 3_100_000, total: 0, locale: en) == FileText.bytes(3_100_000))
        #expect(TransferText.progressValue(bytes: 0, total: 10, locale: en).hasPrefix("0%, "))
        #expect(TransferText.progressValue(bytes: 20, total: 10, locale: en).hasPrefix("100%, "))
    }

    @Test func conflictOptionsKeepTodaysSetAndOrder() {
        let all = ConflictOption.offered(canReplace: true, keepBothOrCancel: false, proposedName: "Snapshot 1 2.jpg")
        #expect(all.map(\.title) == ["Keep Both", "Replace", "Skip", "Cancel Transfer"])
        #expect(all.map(\.explanation) == [
            "Saves this one as “Snapshot 1 2.jpg”.",
            "Replaces the existing file. This can’t be undone.",
            "Keeps the existing file and leaves this item out.",
            "Cancels the whole transfer. Nothing is added to this folder.",
        ])
        #expect(all.map(\.answer) == [.keepBoth, .replace, .skip, .cancel])
        #expect(all.first?.role == nil)
        #expect(all.first(where: { $0.answer == .replace })?.role == .destructive)
        let share = ConflictOption.offered(canReplace: true, keepBothOrCancel: false, proposedName: "Snapshot 1 2.jpg", forShare: true)
        #expect(share.map(\.answer) == all.map(\.answer))
        let noReplace = ConflictOption.offered(canReplace: false, keepBothOrCancel: false, proposedName: "a 2.jpg")
        #expect(noReplace.map(\.title) == ["Keep Both", "Skip", "Cancel Transfer"])
        let pdf = ConflictOption.offered(canReplace: true, keepBothOrCancel: true, proposedName: "Doc 2.pdf")
        #expect(pdf.map(\.title) == ["Keep Both", "Cancel"])
        #expect(pdf.last?.explanation == "Nothing is added to this folder.")
    }
}
