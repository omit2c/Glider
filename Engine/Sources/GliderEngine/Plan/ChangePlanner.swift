/// Compares a scan with the catalog. It writes nothing and opens no file, so preview and real run
/// share it.
public struct ChangePlanner: Sendable {
    private let matcher: RuleMatcher
    private var sources: [SourceComparison]
    private var positions: [ArraySlice<UInt8>: Int] = [:]
    private var plan = ChangePlan()
    private var hasUnreadable = false
    /// How many items of the last backup the scan has found again.
    private(set) var seenAgain = 0

    /// The matcher has to be the one the scan uses. Source names must be unique.
    public init(sources: [KnownSource], matcher: RuleMatcher, cloudMode: CloudMode) {
        self.matcher = matcher
        self.sources = sources.map { SourceComparison($0, skipsOnline: cloudMode == .localOnly) }
        for (position, source) in sources.enumerated() {
            precondition(source.name.components.count == 1, "A source name is a single folder name")
            precondition(positions.updateValue(position, forKey: source.name.bytes[...]) == nil, "Two sources with one name")
        }
    }

    public static func plan<Events: AsyncSequence>(
        _ events: Events, sources: [KnownSource], matcher: RuleMatcher, cloudMode: CloudMode
    ) async -> ChangePlan where Events.Element == ScanEvent, Events.Failure == Never {
        var planner = ChangePlanner(sources: sources, matcher: matcher, cloudMode: cloudMode)
        for await event in events { planner.add(event) }
        return planner.finish()
    }

    public mutating func add(_ event: ScanEvent) {
        switch event {
        case .entry(let entry):
            let (source, path) = locate(entry.path)
            if sources[source].add(path, entry.facts) { seenAgain += 1 }
        case .offloadedPackage(let entry):
            let (source, path) = locate(entry.path)
            if let path { sources[source].addOffloadedPackage(path, entry.facts) }
        case .skipped(let path, let reason):
            let (source, path) = locate(path)
            sources[source].skip(path, reason)
        case .unreadable(let path, let errno):
            let (source, path) = locate(path)
            hasUnreadable = true
            sources[source].plan.unreadable.append(.init(path: path, errno: errno))
        case .suggestion(let suggestion):
            plan.suggestions.append(suggestion)
        case .finished(let isComplete):
            plan.isComplete = isComplete
        }
    }

    public consuming func finish() -> ChangePlan {
        plan.isComplete = plan.isComplete && !hasUnreadable
        for index in sources.indices {
            sources[index].finish(isComplete: plan.isComplete, matcher: matcher)
            plan.sources.append(sources[index].plan)
        }
        return plan
    }

    /// Splits off the name of the source. The path is empty for the source itself.
    private func locate(_ path: RelativePath) -> (source: Int, path: RelativePath?) {
        let name = path.bytes.prefix { $0 != RelativePath.slash }
        guard let source = positions[name] else { preconditionFailure("Scanned an unknown source") }
        return (source, try? RelativePath(validating: Array(path.bytes.dropFirst(name.count + 1))))
    }
}

/// A source together with what the catalog knows about it.
public struct KnownSource: Sendable {
    /// The folder name at the destination.
    public let name: RelativePath
    /// Set once the user has confirmed a new folder.
    var isSameFolder: Bool
    /// Set once the user has confirmed that everything is gone on purpose.
    var mayBeEmpty = false
    var open: [Catalog.Entry]
    var retained: [Catalog.Entry]
    /// What was wrong with a copy when it was last read, if a run should make it again.
    var damaged: [Catalog.Entry.ID: RestoreProblem] = [:]
    /// Copies that belong to another path now, by that path. They only leave theirs once the new one is taken.
    var moves: [RelativePath: Catalog.Entry] = [:]
    /// Glider makes these itself and can make them again. So they do not count toward the limits for many changes.
    var uncounted: Set<RelativePath> = []

    /// A source that was never backed up.
    public init(name: RelativePath) {
        self.name = name
        isSameFolder = true
        open = []
        retained = []
    }

    /// The identifiers describe the folder that is there now, in the form in which they were
    /// registered. If one is unknown, the source counts as replaced.
    public init(
        name: RelativePath, volumeID: String?, rootID: String?, registered: Catalog.Source,
        open: [Catalog.Entry], retained: [Catalog.Entry]
    ) {
        self.name = name
        isSameFolder = volumeID != nil && rootID != nil
            && volumeID == registered.volumeID && rootID == registered.rootID
        self.open = open
        self.retained = retained
    }

    /// Does not register the source, so it is safe for a preview.
    public init(name: RelativePath, volumeID: String?, rootID: String?, in catalog: Catalog) async throws {
        let registered = try await catalog.sources().first { $0.folderName.utf8.elementsEqual(name.bytes) }
        guard let registered else {
            self.init(name: name)
            return
        }
        try await self.init(
            name: name, volumeID: volumeID, rootID: rootID, registered: registered,
            open: catalog.openEntries(of: registered.id), retained: catalog.retainedEntries(of: registered.id))
    }
}
