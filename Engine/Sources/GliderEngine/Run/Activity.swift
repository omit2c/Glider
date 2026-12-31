import Foundation
import Synchronization

/// One line for people who want to watch what a job does.
public struct Activity: Hashable, Sendable {
    public enum Step: Hashable, Sendable {
        case phase(RunProgress.Phase)
        case paused, resumed
        /// The scan is over, and this is what the run has to do.
        case planned(ChangePlan.Summary)

        /// The size is 0 if nobody knows it, as for a package.
        case downloading(Int64)
        case downloaded(Int64, Duration)
        case comparing(Int64)
        /// Only looked different. The backup has the same contents.
        case unchanged
        case copying(Int64)
        /// Complete at the destination, but not at its path yet.
        case copied(Int64, Duration)
        /// So many finished copies and deletions take effect together.
        case placing(Int)
        case folderCreated
        /// The previous copy, if there was one, is where the location says.
        case placed(previous: Catalog.Location?)
        /// A new copy took the place of a damaged or missing one.
        case repaired
        case deleted(Catalog.Location)
        /// The catalog knows everything up to here.
        case recorded(Int)
        /// Makes sure that a server has the right contents before the local copy may go.
        case readingBack(Int64)
        /// macOS has given back the space of the local copy.
        case released
        case kept(RunReport.KeptReason)

        /// The app of the service is closed, was opened by Glider, or is running again.
        case appClosed(CloudService)
        case openingApp(CloudService)
        case appIsBack(CloudService)

        case tryingAgain(RunReport.Reason)
        case omitted(RunReport.Reason)

        case restored(Int64)
        case notRestored(RestoreProblem)
        case checked(Int64)
        case damaged(RestoreProblem)
        case removed
    }

    public let time: Date
    public let step: Step
    /// The full path of the item it is about.
    public let path: RelativePath?

    public init(_ step: Step, _ path: RelativePath? = nil, at time: Date = .now) {
        self.time = time
        self.step = step
        self.path = path
    }
}

/// Keeps what has happened until somebody fetches it. Without a reader, only the newest part stays.
final class ActivityBuffer: Sendable {
    static let limit = 20_000
    private let waiting = Mutex<[Activity]>([])

    func add(_ activity: Activity) {
        waiting.withLock {
            if $0.count >= Self.limit { $0.removeFirst(Self.limit / 2) }
            $0.append(activity)
        }
    }

    func take() -> [Activity] {
        waiting.withLock { waiting in
            defer { waiting = [] }
            return waiting
        }
    }
}
