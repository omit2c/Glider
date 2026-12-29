import ActivityKit
import Foundation

/// What a Live Activity shows about a job. The app fills in finished texts, so the extension needs none of its own.
@available(macOS 27.3, *)
struct JobAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: String
        /// In whole percent, so that not every file causes an update. Unknown until the scan has finished.
        var percent: Int?
        var timeLeft: String?
        /// The symbol for what holds up the job, if anything does.
        var hold: String?
    }

    let preset: UUID
    let name: String
}
