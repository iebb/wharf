#if DEBUG
import Foundation
import WharfTelegram

extension TelegramSamples {
    // Starts on the first request, not at launch. Retries never extend the wait.
    private static let directoryDeadline = Date(timeIntervalSinceNow: 14)

    /// WHARF_SAMPLE_TELEGRAM=wait: one wait, then two cumulative pages of the sample root.
    static func directoryPage(_ root: TelegramPageResult, after cursor: TelegramCursor?) throws -> TelegramPageResult {
        guard mode == "wait" else { return root }
        let remaining = directoryDeadline.timeIntervalSinceNow
        if remaining > 0 { throw TelegramError.floodWait(seconds: Int(remaining.rounded(.up))) }

        // The string cursor is opaque to the browser and stays in the sample.
        let more = TelegramCursor.media("sample-directory")
        let split = 4
        if cursor == more { return root }
        return TelegramPageResult(rows: Array(root.rows.prefix(split)), next: more)
    }
}
#endif
