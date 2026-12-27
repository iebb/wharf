import Foundation
import Testing
@testable import Wharf

@MainActor
struct IconDraftTests {
    private enum PhotoError: Error { case unreadable }

    // Simulate a transfer that can finish even after cancellation, in any order.
    private func pending(_ draft: IconDraft) async throws -> (Task<Void, Never>, CheckedContinuation<Data?, Error>) {
        let (started, signal) = AsyncStream<CheckedContinuation<Data?, Error>>.makeStream()
        let task = draft.loadPhoto {
            try await withCheckedThrowingContinuation { reply in
                signal.yield(reply)
                signal.finish()
            }
        }
        #expect(draft.isLoadingPhoto)
        #expect(draft.choiceForDone == nil)
        var iterator = started.makeAsyncIterator()
        let reply = await iterator.next()
        return (task, try #require(reply))
    }

    @Test func latestPhotoWinsAndOnlyItCanEnableDone() async throws {
        let existing = IconChoice(photo: Data([1]), site: Data([2]), siteFetched: true)
        let draft = IconDraft(kind: .webdav, existing: existing)
        let (first, slowSuccess) = try await pending(draft)
        let (second, staleFailure) = try await pending(draft)
        let (latest, reply) = try await pending(draft)
        #expect(first.isCancelled && second.isCancelled)
        staleFailure.resume(throwing: PhotoError.unreadable)
        await second.value
        #expect(!draft.photoError)
        #expect(draft.photo == existing.photo)
        #expect(draft.choiceForDone == nil)

        reply.resume(returning: Data([3]))
        await latest.value
        slowSuccess.resume(returning: Data([4]))
        await first.value
        #expect(!draft.isLoadingPhoto)
        #expect(draft.selection == .photo)
        #expect(draft.choiceForDone == IconChoice(photo: Data([3]), site: existing.site, siteFetched: true))
    }

    @Test func symbolSwatchDefaultAndCancelSupersedeTransfers() async throws {
        let existing = IconChoice(photo: Data([1]))
        let draft = IconDraft(kind: .ftp, existing: existing)
        let (cancelled, reply) = try await pending(draft)
        draft.cancelPhoto()
        reply.resume(returning: Data([2]))
        await cancelled.value
        #expect(draft.choiceForDone == existing)
        #expect(!draft.photoError)

        let (interrupted, late) = try await pending(draft)
        interrupted.cancel()
        late.resume(returning: Data([2]))
        await interrupted.value
        #expect(draft.choiceForDone == existing)
        #expect(!draft.photoError)

        let (first, photo) = try await pending(draft)
        draft.selectSymbol(name: "star.fill")
        #expect(!draft.isLoadingPhoto)
        photo.resume(returning: Data([3]))
        await first.value
        #expect(draft.choiceForDone?.custom == .symbol(SymbolIcon(symbol: "star.fill", hex: PlaceKind.ftp.hex)))

        let (second, replacement) = try await pending(draft)
        draft.selectSymbol(hex: 0xC9342C)
        replacement.resume(returning: nil)
        await second.value
        #expect(!draft.photoError)
        #expect(draft.choiceForDone?.symbol == SymbolIcon(symbol: "star.fill", hex: 0xC9342C))

        let (third, last) = try await pending(draft)
        draft.selectDefault()
        last.resume(returning: Data([4]))
        await third.value
        #expect(draft.choiceForDone == IconChoice())
    }

    @Test func failureKeepsPreviewAndRetryResetsError() async {
        let existing = IconChoice(symbol: SymbolIcon(symbol: "house.fill", hex: 0x636366))
        let draft = IconDraft(kind: .device, existing: existing)
        await draft.loadPhoto { throw PhotoError.unreadable }.value
        #expect(draft.photoError)
        #expect(draft.choiceForDone == existing)
        await draft.loadPhoto { nil }.value
        #expect(draft.photoError)
        #expect(draft.choiceForDone == existing)
        await draft.loadPhoto { throw CancellationError() }.value
        #expect(!draft.photoError)
        #expect(draft.choiceForDone == existing)
        await draft.loadPhoto { Data([5]) }.value
        #expect(draft.choiceForDone == IconChoice(photo: Data([5])))
    }

    @Test func ftpFirstSymbolHasExactlyOneNamedSelectionAndCanReturnToIt() {
        let draft = IconDraft(kind: .ftp, existing: IconChoice())
        let fill = PlaceKind.ftp.hex
        #expect(!draft.isSelectedColor(fill))
        draft.selectSymbol(name: "book.fill")
        #expect(draft.colors.filter { draft.isSelectedColor($0) } == [fill])
        #expect(IconSymbols.colorName(fill) == "Slate Blue")
        draft.selectSymbol(hex: 0x636366)
        #expect(!draft.isSelectedColor(fill))
        #expect(draft.colors.contains(fill))
        draft.selectSymbol(hex: fill)
        #expect(draft.choiceForDone?.symbol == SymbolIcon(symbol: "book.fill", hex: fill))
    }

    @Test func savedNonPaletteColorIsSelectableWithoutRewritingIt() {
        let saved = IconChoice(symbol: SymbolIcon(symbol: "globe", hex: 0x123456))
        let draft = IconDraft(kind: .ftp, existing: saved)
        #expect(draft.choiceForDone == saved)
        #expect(draft.colors.filter { draft.isSelectedColor($0) } == [0x123456])
        draft.selectSymbol(name: "star.fill")
        #expect(draft.choiceForDone?.symbol?.hex == 0x123456)
        #expect(IconDraft(kind: .smb, existing: IconChoice()).colors == IconSymbols.colors)
    }
}
