public enum FileKind: Int, Sendable, Codable {
    case file = 0
    case folder = 1
    case link = 2
}

/// What `lstat` says about one item, without opening it.
public struct FileFacts: Hashable, Sendable {
    public var kind: FileKind
    public var size: Int64
    public var modifiedNanoseconds: Int64
    public var statusChangedNanoseconds: Int64
    public var inode: UInt64
    public var mode: UInt16
    /// The contents exist only in iCloud.
    public var isOffloaded: Bool

    public init(
        kind: FileKind, size: Int64, modifiedNanoseconds: Int64, statusChangedNanoseconds: Int64,
        inode: UInt64, mode: UInt16, isOffloaded: Bool
    ) {
        self.kind = kind
        self.size = size
        self.modifiedNanoseconds = modifiedNanoseconds
        self.statusChangedNanoseconds = statusChangedNanoseconds
        self.inode = inode
        self.mode = mode
        self.isOffloaded = isOffloaded
    }
}
