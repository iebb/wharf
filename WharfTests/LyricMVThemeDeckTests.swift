import Foundation
import Testing
@testable import Wharf

@MainActor
struct LyricMVThemeDeckTests {
    private func withStore(_ run: (UserDefaults, String) throws -> Void) throws {
        let suite = "LyricMVThemeDeckTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try run(defaults, suite)
    }

    @Test func threeCyclesAcrossShortSessionsPersistOnlyUnusedIDs() throws {
        try withStore { defaults, suite in
            var last: Int?
            var saved: [Int] = []
            for _ in 0..<3 {
                var cycle: [Int] = []
                for turn in 1...24 {
                    // Even the draw immediately after refilling uses a new player.
                    var deck = LyricMVThemeDeck(defaults: defaults)
                    let listen = deck.load(itemID: UUID())
                    let preview = deck.theme
                    if let next = saved.first { #expect(preview == next) }
                    deck.draw(.presentation, listen: listen, activeListen: listen)
                    #expect(deck.theme == preview)
                    #expect(deck.theme != last)
                    cycle.append(deck.theme)
                    last = deck.theme

                    let domain = try #require(defaults.persistentDomain(forName: suite))
                    #expect(Set(domain.keys) == Set([LyricMVThemeDeck.storageKey]))
                    saved = try #require(domain[LyricMVThemeDeck.storageKey] as? [Int])
                    if turn == 24 {
                        #expect(saved.sorted() == Array(1...24))
                        #expect(saved.first != last)
                    } else {
                        #expect((cycle + saved).sorted() == Array(1...24))
                    }
                }
                #expect(cycle.sorted() == Array(1...24))
            }
        }
    }

    @Test func manualAndAutomaticDrawsShareOneDeckIncludingRefills() throws {
        try withStore { defaults, _ in
            var deck = LyricMVThemeDeck(defaults: defaults)
            var listen = deck.load(itemID: UUID())
            var previous: Int?
            for cycle in 0..<3 {
                var ids: [Int] = []
                for turn in 0..<24 {
                    if (cycle * 24 + turn).isMultiple(of: 5) {
                        listen = deck.load(itemID: UUID())
                        deck.draw(.presentation, listen: listen, activeListen: listen)
                    } else {
                        deck.draw(.change, listen: listen, activeListen: listen)
                    }
                    let id = deck.theme
                    #expect(id != previous)
                    // Re-entering the view, including after a manual draw, is free.
                    deck.draw(.presentation, listen: listen, activeListen: listen)
                    #expect(deck.theme == id)
                    ids.append(id)
                    previous = id
                }
                #expect(ids.sorted() == Array(1...24))
            }
        }
    }

    @Test func unseenListensAndStaleActionsDoNotSpendThemes() throws {
        try withStore { defaults, _ in
            var deck = LyricMVThemeDeck(defaults: defaults)
            let preview = deck.theme
            for _ in 0..<30 {
                let unseen = deck.load(itemID: UUID())
                deck.draw(.change, listen: unseen, activeListen: unseen)
                #expect(deck.theme == preview)
            }
            #expect(defaults.object(forKey: LyricMVThemeDeck.storageKey) == nil)
            let old = deck.load(itemID: UUID())
            deck.draw(.presentation, listen: old, activeListen: old)
            let remaining = try #require(defaults.array(forKey: LyricMVThemeDeck.storageKey) as? [Int])
            #expect(remaining.count == 23)

            // The same file queued twice still has distinct load IDs.
            let item = UUID()
            let next = deck.load(itemID: item)
            #expect(next == item)
            #expect(next != old)
            deck.draw(.presentation, listen: old, activeListen: next)
            deck.draw(.change, listen: old, activeListen: next)
            #expect(deck.theme == remaining.first)
            #expect(defaults.array(forKey: LyricMVThemeDeck.storageKey) as? [Int] == remaining)
            deck.draw(.presentation, listen: next, activeListen: next)
            deck.draw(.change, listen: old, activeListen: next)
            #expect(deck.theme == remaining.first)
            #expect(defaults.array(forKey: LyricMVThemeDeck.storageKey) as? [Int] == Array(remaining.dropFirst()))
        }
    }

    @Test func retryBeforeAndAfterManualChangeKeepsTheListenEvenAtZero() throws {
        try withStore { defaults, _ in
            var deck = LyricMVThemeDeck(defaults: defaults)
            let listen = deck.load(itemID: UUID())
            // A retry supplies the existing listen, independent of elapsed time.
            let retry = deck.load(itemID: UUID(), continuingListen: listen)
            #expect(retry == listen)
            #expect(defaults.object(forKey: LyricMVThemeDeck.storageKey) == nil)
            deck.draw(.presentation, listen: retry, activeListen: retry)
            deck.draw(.change, listen: retry, activeListen: retry)
            let chosen = deck.theme
            for _ in 0..<3 {
                let active = deck.load(itemID: UUID(), continuingListen: retry)
                #expect(active == listen)
                deck.draw(.presentation, listen: active, activeListen: active)
                #expect(deck.theme == chosen)
            }
            #expect(defaults.array(forKey: LyricMVThemeDeck.storageKey)?.count == 22)
        }
    }

    @Test func onlyPlayAfterCompletionRenewsOnTheSameItem() throws {
        try withStore { defaults, _ in
            var deck = LyricMVThemeDeck(defaults: defaults)
            let first = deck.load(itemID: UUID())
            deck.draw(.presentation, listen: first, activeListen: first)
            let chosen = deck.theme
            // Pausing, seeking to zero and resuming don't signal natural EOF.
            let resume = deck.replayIfCompleted()
            #expect(resume == nil)
            deck.didPlayToEnd()
            #expect(deck.theme == chosen)
            let replay = deck.replayIfCompleted()
            let second = try #require(replay)
            #expect(second != first)
            #expect(deck.theme != chosen)
            deck.draw(.presentation, listen: first, activeListen: second)
            #expect(defaults.array(forKey: LyricMVThemeDeck.storageKey)?.count == 23)
            deck.draw(.presentation, listen: second, activeListen: second)
            let repeatedPlay = deck.replayIfCompleted()
            #expect(repeatedPlay == nil)
            #expect(defaults.array(forKey: LyricMVThemeDeck.storageKey)?.count == 22)

            // Reloading a cached queue entry on EOF already began a new listen.
            deck.didPlayToEnd()
            _ = deck.load(itemID: UUID())
            let afterLoad = deck.replayIfCompleted()
            #expect(afterLoad == nil)
        }
    }

    @Test func invalidSavedOrdersAreNotDealt() throws {
        try withStore { defaults, _ in
            for invalid in [[], [0], [25], [6, 6]] {
                defaults.set(invalid, forKey: LyricMVThemeDeck.storageKey)
                var deck = LyricMVThemeDeck(defaults: defaults)
                let listen = deck.load(itemID: UUID())
                deck.draw(.presentation, listen: listen, activeListen: listen)
                let saved = try #require(defaults.array(forKey: LyricMVThemeDeck.storageKey) as? [Int])
                #expect(([deck.theme] + saved).sorted() == Array(1...24))
            }
        }
    }
}
