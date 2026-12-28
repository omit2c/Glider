import Synchronization

/// What the user has confirmed for one source after a run held back changes.
public struct Approval: Hashable, Sendable {
    /// How many items may be replaced or removed, as the report or the preview showed it. More than that
    /// is measured against the limits again.
    public var affected = 0
    /// The source may be empty.
    public var allowsEmptySource = false
    /// The folder that is there now takes the place of the earlier one, for example on a new Mac.
    public var allowsNewFolder = false

    public init(affected: Int = 0, allowsEmptySource: Bool = false, allowsNewFolder: Bool = false) {
        self.affected = affected
        self.allowsEmptySource = allowsEmptySource
        self.allowsNewFolder = allowsNewFolder
    }
}

/// Decides for one source whether copies in `Current` may be replaced or removed.
///
/// From 1,000 affected items, or from 10 percent of what was backed up before and at least 20 items,
/// everything of that kind waits until the user has confirmed it. New files are not affected.
final class Protection: Sendable {
    /// Decided before anything is copied, so a held run changes nothing of what is there.
    let isHeld: Bool
    private let previous: Int
    private let approved: Int
    /// Grows when a file turns out to be different although its size and time are the same.
    private let affected: Mutex<Int>

    init(_ plan: ChangePlan.Source, strategy: Strategy, approval: Approval) {
        let extent = plan.extent
        // With an incremental preset, copies of deleted files stay where they are.
        let removals = strategy == .incremental ? extent.clearances : extent.removals
        let affected = removals.count + extent.replacements.count + extent.kindChanges.count
        previous = extent.previous.count
        approved = approval.affected
        self.affected = Mutex(affected)
        let isElsewhere = plan.deletionBlock == .sourceReplaced && affected > 0
        isHeld = isElsewhere || Self.exceedsLimits(affected - approval.affected, of: extent.previous.count)
    }

    func allowsAnotherReplacement() -> Bool {
        if isHeld { return false }
        return affected.withLock { affected in
            guard !Self.exceedsLimits(affected + 1 - approved, of: previous) else { return false }
            affected += 1
            return true
        }
    }

    static func exceedsLimits(_ affected: Int, of previous: Int) -> Bool {
        affected >= 1_000 || affected >= 20 && affected * 10 >= previous
    }
}
