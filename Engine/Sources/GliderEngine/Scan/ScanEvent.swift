/// All paths start with the name of their source, as in the backup folder: `Documents/Project/Quote.pdf`.
public enum ScanEvent: Sendable {
    /// Folders come before their contents, starting with the source itself. A folder that is entered
    /// only for the sake of an exception is an entry too.
    case entry(ScannedEntry)
    /// A file package that exists only in iCloud. Looking into it would download all of it, so nothing is
    /// known about its contents.
    case offloadedPackage(ScannedEntry)
    /// The item or the listing of the folder could not be read, so the scan is incomplete. What the
    /// folder contains may be reported partly or not at all.
    case unreadable(RelativePath, errno: Int32)
    /// Seen but left out, together with everything below it. Never a sign of a deletion.
    case skipped(RelativePath, SkipReason)
    case suggestion(FolderSuggestion)
    /// Always the last event. A stream that ends without it was canceled and is incomplete.
    case finished(isComplete: Bool)
}

public struct ScannedEntry: Hashable, Sendable {
    public var path: RelativePath
    public var facts: FileFacts

    public init(path: RelativePath, facts: FileFacts) {
        self.path = path
        self.facts = facts
    }
}

public enum SkipReason: Hashable, Sendable {
    case excluded
    /// Another volume is mounted here.
    case otherVolume
    /// A socket, pipe or device.
    case specialFile
    /// A hard link to a folder that contains it.
    case loop
    /// Not in the Photos library any more, but Photos has not confirmed that it was deleted.
    case notConfirmed
}
