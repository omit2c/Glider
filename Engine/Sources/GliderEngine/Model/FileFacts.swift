public enum FileKind: Int, Sendable, Codable {
    case file = 0
    case folder = 1
    case link = 2
}

/// What Finder shows as "Locked", and whether it shows an item at all.
public struct FinderFlags: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let hidden = FinderFlags(rawValue: 1)
    public static let locked = FinderFlags(rawValue: 2)
}

/// What `lstat` says about one item, without opening it.
public struct FileFacts: Hashable, Sendable, Codable {
    public var kind: FileKind
    public var size: Int64
    public var modifiedNanoseconds: Int64
    public var statusChangedNanoseconds: Int64
    public var inode: UInt64
    public var mode: UInt16
    /// The contents exist only in iCloud.
    public var isOffloaded: Bool
    /// Empty if the volume does not tell.
    public var createdNanoseconds: Int64?
    public var finderFlags: FinderFlags

    public init(
        kind: FileKind, size: Int64, modifiedNanoseconds: Int64, statusChangedNanoseconds: Int64,
        inode: UInt64, mode: UInt16, isOffloaded: Bool, createdNanoseconds: Int64? = nil, finderFlags: FinderFlags = []
    ) {
        self.kind = kind
        self.size = size
        self.modifiedNanoseconds = modifiedNanoseconds
        self.statusChangedNanoseconds = statusChangedNanoseconds
        self.inode = inode
        self.mode = mode
        self.isOffloaded = isOffloaded
        self.createdNanoseconds = createdNanoseconds
        self.finderFlags = finderFlags
    }
}

extension FileFacts {
    /// Tells whether two looks at a source found the same modification time.
    ///
    /// Downloading from iCloud moved the time by up to 80 ns in our measurements, while the contents
    /// stayed the same. Copies at the destination have their own, stricter rule in `FoundItem`.
    static func isSameSourceTime(_ first: Int64, _ second: Int64) -> Bool {
        let (difference, overflow) = first.subtractingReportingOverflow(second)
        return !overflow && difference.magnitude < 1_000
    }

    /// True if nothing suggests that the item changed since an earlier look at it.
    ///
    /// Downloading or releasing a file always changes its status change time, so between an offloaded
    /// and a local look that time proves nothing.
    func isUnchanged(since earlier: FileFacts) -> Bool {
        isUnchangedExceptStatus(since: earlier)
            && (statusChangedNanoseconds == earlier.statusChangedNanoseconds || isOffloaded != earlier.isOffloaded)
    }

    /// Without the time of the last status change, which macOS also moves for its own notes.
    func isUnchangedExceptStatus(since earlier: FileFacts) -> Bool {
        kind == earlier.kind && size == earlier.size && inode == earlier.inode && mode == earlier.mode
            && Self.isSameSourceTime(modifiedNanoseconds, earlier.modifiedNanoseconds)
    }
}
