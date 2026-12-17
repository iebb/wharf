import ActivityKit
import Foundation

nonisolated struct WharfLyricsAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        let current: String?
        let next: String?
        let paused: Bool
    }

    let sessionID: UUID
}
