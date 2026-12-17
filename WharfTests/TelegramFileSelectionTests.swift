import Testing
@testable import Wharf

struct TelegramFileSelectionTests {
    private func row(_ id: String) -> TelegramRow {
        TelegramRow(item: EngineItem(name: "Duplicate.jpg", path: id, isDir: false, size: 30, hasSize: true), kind: .file)
    }

    @Test func idsExcludeDirectoriesAndTargetsKeepDisplayOrderAcrossPages() {
        let first = row("m1"), second = row("m2")
        var folder = row("folder")
        folder.item.isDir = true
        var topic = row("topic")
        topic.kind = .topic
        let page = [first, folder, topic]
        let selected = TelegramFileSelection.ids(in: page)
        #expect(selected == [first.id])
        let appended = page + [second]
        #expect(TelegramFileSelection.targets(selected, in: appended) == [first])
        let all = TelegramFileSelection.ids(in: appended)
        #expect(TelegramFileSelection.targets(all, in: Array(appended.reversed())) == [second, first])
        #expect(all.intersection(TelegramFileSelection.ids(in: [second])) == [second.id])
        #expect(selected.intersection(TelegramFileSelection.ids(in: [second])).isEmpty)
    }

    @Test func noPartialTargetsWhenOneMessageCannotBeResolved() {
        let first = row("m1")
        var second = row("m2")
        let selection: Set<String> = [first.id, second.id]
        #expect(TelegramFileSelection.targets(selection, in: [second]).isEmpty)
        #expect(TelegramFileSelection.targets(selection, in: [first, first]).isEmpty)
        #expect(TelegramFileSelection.targets(selection, in: [first, second, second]).isEmpty)
        second.item.isDir = true
        #expect(TelegramFileSelection.targets(selection, in: [first, second]).isEmpty)
        second.item.isDir = false
        second.protected = true
        #expect(TelegramFileSelection.targets(selection, in: [first, second]).isEmpty)
    }
}
