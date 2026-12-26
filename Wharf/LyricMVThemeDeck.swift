import Foundation

/// The player owns one deck. Only the unused theme IDs survive a launch;
/// neither the current draw nor any playback identity goes into defaults.
@MainActor
struct LyricMVThemeDeck {
    enum Request { case presentation, change }

    static let themes = 1...24
    static let storageKey = "lyrics.posterPop.remaining.v1"
    private let defaults: UserDefaults
    private var remaining: [Int]
    private var current: Int?
    private var completed = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.array(forKey: Self.storageKey) as? [Int],
           !saved.isEmpty, saved.count <= Self.themes.count,
           saved.allSatisfy({ Self.themes.contains($0) }), Set(saved).count == saved.count {
            remaining = saved
        } else {
            remaining = Self.themes.shuffled()
        }
    }

    // Rendering can see the exact first frame before onAppear commits it.
    var theme: Int { current ?? remaining[0] }

    mutating func load(itemID: UUID, continuingListen: UUID? = nil) -> UUID {
        completed = false
        if let continuingListen { return continuingListen }
        current = nil
        return itemID
    }

    // Only natural completion arms a replay, not a seek or a clock estimate.
    mutating func didPlayToEnd() { completed = true }

    mutating func replayIfCompleted() -> UUID? {
        guard completed else { return nil }
        return load(itemID: UUID())
    }

    mutating func draw(_ request: Request, listen: UUID, activeListen: UUID) {
        guard listen == activeListen else { return }
        switch request {
        case .presentation: guard current == nil else { return }
        case .change: guard current != nil else { return }
        }
        let id = remaining.removeFirst()
        current = id
        if remaining.isEmpty {
            // Refill before saving so even a relaunch exactly on the boundary
            // needs no last-drawn ID, cursor or separate write.
            remaining = Self.themes.filter { $0 != id }.shuffled()
            let slot = Int.random(in: 1...remaining.count)
            remaining.insert(id, at: slot)
        }
        defaults.set(remaining, forKey: Self.storageKey)
    }
}
