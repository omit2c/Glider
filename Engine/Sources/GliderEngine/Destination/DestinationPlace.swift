/// A spot inside a backup set. `run` is the folder name of a run.
public enum DestinationPlace: Hashable, Sendable {
    case staging(run: String, step: String)
    case current(RelativePath)
    case versions(run: String, RelativePath)
    case deleted(run: String, RelativePath)

    /// Relative to the backup set. Because this is a `RelativePath`, it cannot lead out of it.
    func path() throws -> RelativePath {
        switch self {
        case .staging(let run, let step):
            try RelativePath(".glider/staging").appending(Array(run.utf8)).appending(Array(step.utf8))
        case .current(let path): try Self.join(RelativePath("Current"), path)
        case .versions(let run, let path): try Self.join(RelativePath("Versions").appending(Array(run.utf8)), path)
        case .deleted(let run, let path): try Self.join(RelativePath("Deleted").appending(Array(run.utf8)), path)
        }
    }

    private static func join(_ folder: RelativePath, _ path: RelativePath) throws -> RelativePath {
        try RelativePath(validating: folder.bytes + [RelativePath.slash] + path.bytes)
    }
}

/// What is at a place right now.
public struct FoundItem: Hashable, Sendable {
    /// Empty for sockets, pipes and devices.
    public var kind: FileKind?
    public var copy: Catalog.Version.Destination

    /// True if this is still the copy the catalog knows.
    ///
    /// Right after writing, a network share may report the exact time from the cache and later only
    /// what the server stored. A coarser time therefore counts as equal if it is a round value.
    public func matches(_ known: Catalog.Version.Destination) -> Bool {
        guard kind == .file || kind == .link, copy.size == known.size else { return false }
        let found = copy.modifiedNanoseconds
        let (difference, overflow) = found.subtractingReportingOverflow(known.modifiedNanoseconds)
        guard !overflow else { return false }
        return difference == 0 || Self.timeSteps.contains { found % $0 == 0 && difference.magnitude < $0 }
    }

    /// SMB stores 100 ns, exFAT 10 ms, HFS+ one second and FAT two.
    private static let timeSteps: [Int64] = [100, 10_000_000, 1_000_000_000, 2_000_000_000]
}

/// One rename inside the backup set. There is no state in between, so after a crash the files alone
/// tell whether it happened: see `DestinationStore.state(of:)`.
///
/// A versioned replacement takes two moves: the old file to `Versions`, then the new one to `Current`.
public struct Move: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case pending
        case done
        /// Neither before nor after the move. Nothing may be touched until this is resolved.
        case blocked(DestinationError)
    }

    public var from: DestinationPlace
    public var to: DestinationPlace
    /// The file that moves, as the catalog or the staging step recorded it.
    public var copy: Catalog.Version.Destination
    /// The file that is lost by the move. Without it, the target must be free.
    public var replacing: Catalog.Version.Destination?

    public init(
        from: DestinationPlace, to: DestinationPlace, copy: Catalog.Version.Destination,
        replacing: Catalog.Version.Destination? = nil
    ) {
        self.from = from
        self.to = to
        self.copy = copy
        self.replacing = replacing
    }
}
