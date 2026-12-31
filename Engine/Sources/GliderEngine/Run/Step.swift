import Foundation

/// One change to one item, with everything needed to finish or undo it after a crash: the moves at the
/// destination and what the catalog has to learn from them. Steps are stored in the journal.
struct Step: Codable, Sendable {
    /// The folder name of the source.
    let source: RelativePath
    /// Relative to the source.
    let path: RelativePath
    /// Copies that leave `Current` first, in this order. Contents come before their folder.
    var clears: [Departure] = []
    var content = Content.none

    enum Content: Codable, Sendable {
        /// Only copies leave.
        case none
        /// It may still be there from a time when the preset kept everything.
        case folder(Catalog.Version, isKept: Bool)
        case copy(Copy)
        /// Nothing changes at the destination.
        case catalogOnly(Catalog.Change)
    }

    /// A staged file or link that moves to `Current`.
    struct Copy: Codable, Sendable {
        let staged: DestinationPlace
        let version: Catalog.Version
        /// The copy that is there now.
        let previous: Departure?
        /// Set if it is damaged or missing, and the new one has the contents it should have. Empty in the
        /// journals of older versions.
        var repairs: Bool?
        /// Set if this is no staged copy but one in `Current` that only gets another path.
        var movedFrom: Departure?

        var isRepair: Bool { repairs == true }
    }

    /// A copy that leaves `Current`, or a folder without contents.
    struct Departure: Codable, Sendable {
        enum Target: String, Codable {
            /// Stays where it is, and only the catalog marks it as deleted.
            case current
            case versions, deleted
            /// Replaced by the new copy, or a folder that goes away.
            case removed
        }

        let entry: Catalog.Entry.ID
        let path: RelativePath
        let kind: FileKind
        let copy: Catalog.Version.Destination?
        /// False if the item was already gone at the source, and only its copy was kept.
        let isOpen: Bool
        let target: Target

        init(_ entry: Catalog.Entry, to target: Target) {
            self.entry = entry.id
            path = entry.path
            kind = entry.version.kind
            copy = entry.version.destination
            isOpen = entry.endRun == nil
            self.target = target
        }

        /// Returns nothing if there is nothing to record.
        func change(_ location: Catalog.Location) -> Catalog.Change? {
            if isOpen { return .deleted(path, to: location) }
            return location == .current ? nil : .moved(entry, to: location)
        }
    }
}

/// Where the strategies differ.
extension Strategy {
    /// What happens to a copy when a new one takes its path.
    var targetOfReplaced: Step.Departure.Target { self == .versioned ? .versions : .removed }

    /// What happens to a copy whose original is gone.
    func target(ofDeleted entry: Catalog.Entry) -> Step.Departure.Target {
        if self == .incremental { return .current }
        return entry.version.kind == .folder ? .removed : .deleted
    }

    /// What happens to copies that are in the way of a new one. Incremental presets promise to keep them
    /// as well, only not at their path.
    func target(ofCleared entry: Catalog.Entry, for path: RelativePath) -> Step.Departure.Target {
        if entry.version.kind == .folder { return .removed }
        return self == .versioned && entry.path == path && entry.endRun == nil ? .versions : .deleted
    }
}

extension Step {
    /// Publishes a staged copy.
    init(_ copy: StagedCopy, for item: ChangePlan.Item, of source: RelativePath, _ strategy: Strategy) {
        self.source = source
        path = item.path
        clears = item.clearFirst.map { Departure($0, to: strategy.target(ofCleared: $0, for: item.path)) }
        let isCleared = item.clearFirst.contains { $0.path == item.path }
        let isRepair = item.isRepair && item.previous.map { copy.hasSameContents(as: $0.version) } == true
        // Nobody needs a damaged copy as an earlier version.
        let previous = isCleared ? nil : item.previous.map { Departure($0, to: isRepair ? .removed : strategy.targetOfReplaced) }
        content = .copy(Copy(staged: copy.place, version: copy.version(at: item.path), previous: previous, repairs: isRepair ? true : nil))
    }

    /// Gives a copy another path. Only for strategies that keep no earlier states, because those have it at the old one.
    init(moving old: Catalog.Entry, for item: ChangePlan.Item, of source: RelativePath, _ strategy: Strategy) {
        self.source = source
        path = item.path
        clears = item.clearFirst.filter { $0.id != old.id }.map { Departure($0, to: strategy.target(ofCleared: $0, for: item.path)) }
        let version = Catalog.Version(
            path: item.path, facts: FileFacts(old.version), sha256: old.version.sha256, linkTarget: old.version.linkTarget,
            attributesSHA256: old.version.attributesSHA256, destination: old.version.destination!)
        content = .copy(Copy(
            staged: .current(source.appending(old.path)), version: version,
            previous: item.previous.map { Departure($0, to: strategy.targetOfReplaced) }, movedFrom: Departure(old, to: .removed)))
    }

    /// Creates a folder.
    init(folder item: ChangePlan.Item, of source: RelativePath, _ strategy: Strategy) {
        self.source = source
        path = item.path
        clears = item.clearFirst.map { Departure($0, to: strategy.target(ofCleared: $0, for: item.path)) }
        let isKept = item.previous?.version.kind == .folder && !item.clearFirst.contains { $0.path == item.path }
        content = .folder(.init(path: item.path, facts: item.facts), isKept: isKept)
    }

    init(deletionOf entry: Catalog.Entry, of source: RelativePath, _ strategy: Strategy) {
        self.source = source
        path = entry.path
        clears = [Departure(entry, to: strategy.target(ofDeleted: entry))]
    }

    init(_ change: Catalog.Change, at path: RelativePath, of source: RelativePath) {
        self.source = source
        self.path = path
        content = .catalogOnly(change)
    }
}

/// What came of a step.
struct StepOutcome: Sendable {
    var changes: [Catalog.Change] = []
    /// What the user has to know, by the path it concerns.
    var problems: [(path: RelativePath, reason: RunReport.Reason)] = []
    /// Copies that the catalog knew and the destination does not have any more.
    var missing: [RelativePath] = []
}

/// Carries out steps at the destination and sorts out those that a crash has interrupted.
///
/// All calls block and belong on an `IOThreadPool`. An error means that the state is unknown. Problems
/// with a single item are part of the outcome instead.
///
/// A step can take long, because it may have to read a large file back or empty a large folder. So all of
/// them get a `checkpoint`, which shows that they are still moving.
struct StepRunner: Sendable {
    let store: DestinationStore
    let run: Catalog.Run
    /// Held by every call that still runs, also by one that was given up. So no later run can start while
    /// an old move may still take effect.
    let lock: RunLock?
    let hook: @Sendable (RunPoint) throws -> Void

    // MARK: Normally

    func carryOut(_ step: Step, checkpoint: () throws -> Void) throws -> StepOutcome {
        var outcome = StepOutcome()
        let isClear = try clear(step, &outcome, checkpoint)
        switch step.content {
        case .none: break
        case .catalogOnly(let change): outcome.changes.append(change)
        case .folder(let version, let isKept):
            guard isClear else { break }
            let failed = try reason { try store.createFolder(full(step.path, step)) }
            if let failed { outcome.problems.append((step.path, failed)) } else {
                outcome.changes.append(isKept ? .replaced(version, previous: .removed) : .added(version))
            }
        case .copy(let copy):
            // An unused copy stays until the end of the run. If it went now, a crash before the catalog
            // knows would leave a step that nobody can explain.
            guard try isClear && publish(copy, of: step, &outcome) else { break }
            if let left = copy.movedFrom?.change(.removed) { outcome.changes.append(left) }
            try hook(.published(full(step.path, step)))
        }
        return outcome
    }

    /// Returns false if something could not leave. Repeating it changes nothing.
    ///
    /// `isPublished` says that the new copy is at its path already. Then everything had left before.
    private func clear(
        _ step: Step, _ outcome: inout StepOutcome, isPublished: Bool = false, _ checkpoint: () throws -> Void
    ) throws -> Bool {
        var isClear = true
        for departure in step.clears {
            try checkpoint()
            let path = full(departure.path, step)
            var location = location(departure.target)
            if departure.kind == .folder {
                // Whatever is left in it is unknown to the catalog. A new item at this path will notice.
                if departure.target != .current, let failed = try reason({ _ = try store.removeFolder(path) }) {
                    outcome.problems.append((departure.path, failed))
                    isClear = false
                    continue
                }
            } else if departure.target != .current {
                do {
                    try store.perform(Move(from: .current(path), to: place(departure.target, path), copy: departure.copy!))
                } catch DestinationError.changedOutside(.current, found: nil) {
                    outcome.missing.append(departure.path)
                    location = .removed
                } catch {
                    guard let reason = RunReport.Reason(error) else { throw error }
                    // It may have left before an interruption, with the new item at its path already.
                    if try !matches(place(departure.target, path), departure.copy) {
                        guard isPublished, reason == .destinationChanged else {
                            outcome.problems.append((departure.path, reason))
                            isClear = false
                            continue
                        }
                        // What is there now is the new item, so this copy was missing before.
                        outcome.missing.append(departure.path)
                        location = .removed
                    }
                }
                try hook(.cleared(path))
            }
            if let change = departure.change(location) { outcome.changes.append(change) }
        }
        return isClear
    }

    /// Returns false if the item could not be published. Then its previous copy is where the outcome says.
    private func publish(_ copy: Step.Copy, of step: Step, _ outcome: inout StepOutcome) throws -> Bool {
        let path = full(step.path, step), target = DestinationPlace.current(path), new = copy.version.destination!
        let move = Move(from: copy.staged, to: target, copy: new)
        var problem: RunReport.Reason?
        guard let previous = copy.previous else {
            problem = try reason {
                do { try store.perform(move) } catch let error as DestinationError {
                    // Without its catalog, Glider may have published this very file before.
                    guard case .nameTaken = error, try store.holds(copy.version, at: target) else { throw error }
                }
            }
            if let problem { outcome.problems.append((step.path, problem)) } else { outcome.changes.append(.added(copy.version)) }
            return problem == nil
        }

        var isMissing = false, isArchived = false
        problem = try reason {
            do {
                if previous.target == .versions {
                    try store.perform(Move(from: target, to: place(.versions, path), copy: previous.copy!))
                    isArchived = true
                } else {
                    try store.perform(Move(from: copy.staged, to: target, copy: new, replacing: previous.copy!))
                }
            } catch DestinationError.changedOutside(.current, found: nil) {
                isMissing = true
            }
        }
        if problem == nil, isArchived || isMissing {
            if isArchived { try hook(.archived(path)) }
            problem = try reason { try store.perform(move) }
        }
        if isMissing { outcome.missing.append(step.path) }
        guard let problem else {
            outcome.changes.append(copy.isRepair ? .repaired(copy.version) : .replaced(copy.version, previous: isArchived ? location(.versions) : .removed))
            return true
        }
        outcome.problems.append((step.path, problem))
        // Nothing is worse than before, and the next run tries again.
        if copy.isRepair { return false }
        // The old copy goes back, unless something else has taken its place just now.
        if isArchived, try reason({ try unarchive(previous, path) }) != nil, let change = previous.change(location(.versions)) {
            outcome.changes.append(change)
        }
        if isMissing, let change = previous.change(.removed) { outcome.changes.append(change) }
        return false
    }

    private func unarchive(_ previous: Step.Departure, _ path: RelativePath) throws {
        try store.perform(Move(from: place(.versions, path), to: .current(path), copy: previous.copy!))
    }

    // MARK: After an interruption

    /// Finishes or undoes a step that may have happened completely, in part or not at all. Returns
    /// nothing if the files do not tell. Then nothing was changed.
    ///
    /// A copy whose step had not begun is only used after reading it back, because a power failure may
    /// have left it damaged. Once a step has begun, the destination had confirmed the copy.
    func recover(_ step: Step, acceptingUnclear: Bool, checkpoint: () throws -> Void) throws -> StepOutcome? {
        try hook(.recovering(full(step.path, step)))
        guard case .copy(let copy) = step.content else { return try carryOut(step, checkpoint: checkpoint) }
        let path = full(step.path, step), target = DestinationPlace.current(path)
        let old = copy.previous.flatMap(\.copy)
        let hasBegun = try step.clears.contains { departure in
            try departure.kind != .folder && departure.target != .current
                && matches(place(departure.target, full(departure.path, step)), departure.copy)
        }
        let isArchived = try copy.previous?.target == .versions && matches(place(.versions, path), old)

        if try matches(copy.staged, copy.version.destination) {
            if try hasBegun || isArchived || store.holds(copy.version, at: copy.staged, checkpoint: checkpoint) {
                return try carryOut(step, checkpoint: checkpoint)
            }
            return StepOutcome()
        }

        // The staged copy is gone: it was published, or an earlier recovery has cleaned up.
        func looksOld(_ current: FoundItem?) -> Bool { old.map { current?.matches($0) == true } ?? (current == nil) }
        func isPublished(_ current: FoundItem?) throws -> Bool {
            guard current?.matches(copy.version.destination!) == true else { return false }
            // Old and new copy can have the same size and time.
            return try !looksOld(current) || isArchived || store.holds(copy.version, at: target, checkpoint: checkpoint)
        }
        var outcome = StepOutcome()
        // The catalog has to learn of everything that made room, also of folders, which leave no trace.
        let wasPublished = try !step.clears.isEmpty && isPublished(store.look(at: target))
        if hasBegun || wasPublished { _ = try clear(step, &outcome, isPublished: wasPublished, checkpoint) }
        let current = try store.look(at: target)
        if try isPublished(current) {
            if copy.isRepair {
                outcome.changes.append(.repaired(copy.version))
            } else if let previous = copy.previous {
                if previous.target == .versions, !isArchived { outcome.missing.append(step.path) }
                outcome.changes.append(.replaced(copy.version, previous: isArchived ? location(.versions) : .removed))
            } else {
                outcome.changes.append(.added(copy.version))
            }
            if let left = copy.movedFrom?.change(.removed) { outcome.changes.append(left) }
            return outcome
        }
        if let previous = copy.previous, isArchived, current == nil {
            try unarchive(previous, path)
            return outcome
        }
        // Whatever became of a copy that was no good already, nothing is lost.
        if looksOld(current) || copy.isRepair { return outcome }
        guard acceptingUnclear else { return nil }
        // Whatever is there now stays. The catalog forgets the copy that it had at this path.
        if let previous = copy.previous, let change = previous.change(isArchived ? location(.versions) : .removed) {
            outcome.changes.append(change)
        }
        return outcome
    }

    /// Checks a step whose result is already in the catalog. A server that lost its power may have
    /// forgotten moves it had confirmed. If the staged copy is there again, the moves are repeated.
    ///
    /// `known` is what the catalog has at this path now. The step may have failed, and then there is
    /// nothing to confirm.
    func confirm(
        _ step: Step, known: Catalog.Version?, acceptingUnclear: Bool, checkpoint: () throws -> Void
    ) throws -> StepOutcome? {
        guard case .copy(let copy) = step.content, let known, known.isSameCopy(as: copy.version) else { return StepOutcome() }
        let target = DestinationPlace.current(full(step.path, step))
        // The damaged copy can have the same size and time.
        if try copy.isRepair ? store.holds(copy.version, at: target, checkpoint: checkpoint) : matches(target, copy.version.destination) {
            return StepOutcome()
        }
        if try matches(copy.staged, copy.version.destination) {
            let repeated = try carryOut(step, checkpoint: checkpoint)
            if repeated.problems.isEmpty { return StepOutcome() }
        }
        if copy.isRepair { return StepOutcome() }
        return acceptingUnclear ? StepOutcome(changes: [.deleted(step.path, to: .removed)]) : nil
    }

    // MARK: Helpers

    private func full(_ path: RelativePath, _ step: Step) -> RelativePath { step.source.appending(path) }

    private func matches(_ place: DestinationPlace, _ copy: Catalog.Version.Destination?) throws -> Bool {
        guard let copy else { return false }
        return try store.look(at: place)?.matches(copy) == true
    }

    private func place(_ target: Step.Departure.Target, _ path: RelativePath) -> DestinationPlace {
        target == .versions ? .versions(run: run.folderName, path) : .deleted(run: run.folderName, path)
    }

    private func location(_ target: Step.Departure.Target) -> Catalog.Location {
        switch target {
        case .current: .current
        case .versions: .versions(run.id)
        case .deleted: .deleted(run.id)
        case .removed: .removed
        }
    }

    /// Returns why the item failed. Other errors concern the whole destination.
    private func reason(_ work: () throws -> Void) throws -> RunReport.Reason? {
        do {
            try work()
            return nil
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            return reason
        }
    }
}

extension Catalog.Version {
    /// Compares only what a later look at the source cannot change.
    fileprivate func isSameCopy(as other: Self) -> Bool {
        kind == other.kind && destination == other.destination && sha256 == other.sha256 && linkTarget == other.linkTarget
    }
}
