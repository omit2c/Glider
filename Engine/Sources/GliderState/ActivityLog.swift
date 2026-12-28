import GliderEngine
import Observation

/// What a job has done so far, for the view that shows it line by line.
@MainActor @Observable public final class ActivityLog {
    /// More than this helps nobody, and a run can have millions of steps.
    public static let limit = 10_000

    public private(set) var entries: [Activity] = []
    /// How many entries there have ever been. A view uses it to find out which ones it does not have yet.
    public private(set) var count = 0

    public init() {}

    func add(_ new: [Activity]) {
        guard !new.isEmpty else { return }
        count += new.count
        entries += new
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    public func clear() { entries = [] }

    /// What has come since there were `count` entries, as far as it is still here.
    public func entries(since count: Int) -> ArraySlice<Activity> { entries.suffix(max(0, self.count - count)) }
}
