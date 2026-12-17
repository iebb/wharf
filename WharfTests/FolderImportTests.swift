import Foundation
import Testing
@testable import Wharf

@MainActor
struct FolderImportTests {
    @Test func failuresAndNameConflictsDoNotAbortTheRestOfTheImport() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        let other = root.appendingPathComponent("Other", isDirectory: true)
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        let a = root.appendingPathComponent("A.txt")
        let unavailable = root.appendingPathComponent("B.txt") // A picker URL that no longer opens.
        let c = root.appendingPathComponent("C.txt")
        let duplicate = other.appendingPathComponent(a.lastPathComponent)
        let existing = root.appendingPathComponent("Existing.txt")
        let unavailableToo = root.appendingPathComponent("Missing.txt")
        try Data([1]).write(to: a)
        try Data([2]).write(to: duplicate)
        try Data([3]).write(to: c)
        try Data([4]).write(to: existing)
        try Data([5]).write(to: destination.appendingPathComponent(existing.lastPathComponent))

        var reloads = 0
        var refreshedNames: Set<String> = []
        let result = await FolderImport.run([a, unavailable, duplicate, existing, unavailableToo, c], into: destination) {
            reloads += 1
            refreshedNames = Set((try? manager.contentsOfDirectory(atPath: destination.path)) ?? [])
        }
        #expect(result.added == 2)
        #expect(result.summary == "2 added, 2 skipped, 2 failed.")
        #expect(result.details.contains("Skipped “A.txt”. An item with that name already exists."))
        #expect(result.details.contains("Couldn’t add “B.txt”."))
        #expect(result.failed == ["B.txt", "Missing.txt"])
        #expect(result.skipped == ["A.txt", "Existing.txt"])
        #expect(reloads == 1)
        #expect(refreshedNames == ["A.txt", "C.txt", "Existing.txt"])
        #expect(try Data(contentsOf: destination.appendingPathComponent("A.txt")) == Data([1]))
        #expect(try Data(contentsOf: destination.appendingPathComponent("Existing.txt")) == Data([5]))
        #expect(try Data(contentsOf: destination.appendingPathComponent("C.txt")) == Data([3]))

        let retry = await FolderImport.run([a, unavailable, c], into: destination) { reloads += 1 }
        #expect(retry.summary == "2 skipped, 1 failed.")
        #expect(retry.skipped == ["A.txt", "C.txt"])
        #expect(reloads == 1) // Nothing changed this time.
    }
}
