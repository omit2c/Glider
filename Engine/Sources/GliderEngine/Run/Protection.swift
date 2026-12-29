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
    /// Files of photos that are not in the library any more. The user says that these photos were deleted, although Photos
    /// has not. Goes for nothing else that is missing by now.
    public var deletedPhotos: Set<RelativePath> = []

    public init(
        affected: Int = 0, allowsEmptySource: Bool = false, allowsNewFolder: Bool = false, deletedPhotos: Set<RelativePath> = []
    ) {
        self.affected = affected
        self.allowsEmptySource = allowsEmptySource
        self.allowsNewFolder = allowsNewFolder
        self.deletedPhotos = deletedPhotos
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
        let affected = Self.affected(plan.extent, strategy)
        previous = plan.extent.previous.count
        approved = approval.affected
        self.affected = Mutex(affected)
        let isElsewhere = plan.deletionBlock == .sourceReplaced && affected > 0
        isHeld = isElsewhere || Self.exceedsLimits(affected - approval.affected, of: plan.extent.previous.count)
    }

    static func affected(_ extent: ChangePlan.Extent, _ strategy: Strategy) -> Int {
        // With an incremental preset, copies of deleted files stay where they are.
        let removals = strategy == .incremental ? extent.clearances : extent.removals
        return removals.count + extent.replacements.count + extent.kindChanges.count
    }

    /// Asks for changes that the plan did not have yet, and counts them if they are allowed.
    func allows(more count: Int) -> Bool {
        if isHeld { return false }
        return affected.withLock { affected in
            guard !Self.exceedsLimits(affected + count - approved, of: previous) else { return false }
            affected += count
            return true
        }
    }

    static func exceedsLimits(_ affected: Int, of previous: Int) -> Bool {
        affected >= 1_000 || affected >= 20 && affected * 10 >= previous
    }
}
