/// What a run would do. The preview shows it, the run carries it out.
///
/// Paths are relative to their source, as in the catalog. Only suggestions start with the name of the
/// source, because rules do too.
public struct ChangePlan: Sendable {
    public var sources: [Source] = []
    public var suggestions: [FolderSuggestion] = []
    /// False if anything could not be read or the scan was canceled. Then nothing is deleted.
    public var isComplete = false

    public var summary: Summary { sources.reduce(into: Summary()) { $0 += $1.summary } }

    public struct Source: Sendable {
        public let name: RelativePath
        /// Folders come before their contents, and must be published in this order.
        public var items: [Item] = []
        /// Gone at the source and still in `Current`. Contents come before their folder. Entries that
        /// have to make room for an item are not here but in its `clearFirst`.
        public var deletions: [Catalog.Entry] = []
        /// Why nothing may be deleted in this source.
        public var deletionBlock: DeletionBlock?

        /// Still backed up, but no longer part of the backup. Never deleted without being asked.
        public var outOfScope: [OutOfScope] = []
        /// Not found, but the scan does not prove that they are gone.
        public var unconfirmed: [Catalog.Entry] = []

        /// New or changed at the source, but not backed up by this run.
        public var blocked: [Blocked] = []
        /// New or changed files and file packages that exist only in iCloud, if nothing may be downloaded.
        public var skippedOnline: [ScannedEntry] = []
        /// File packages that are new or changed and exist only in iCloud. Their contents are unknown until
        /// they have been downloaded.
        public var offloadedPackages: [ScannedEntry] = []
        /// Left out by the scan, together with everything below.
        public var skipped: [Skipped] = []
        public var unreadable: [Unreadable] = []

        public var summary = Summary()
        public var extent = Extent()

        init(name: RelativePath) { self.name = name }
    }

    /// One scanned item that needs work.
    public struct Item: Sendable {
        public enum Change: Hashable, Sendable {
            /// The catalog has no open entry for this path.
            case new
            /// For a folder, only its time or permissions differ.
            case changed
            /// A file became a folder, a link became a file and so on.
            case kindChanged
            /// Size and time match, but the item was touched. Its contents, or the target of a link,
            /// have to be compared at the source. Only a difference makes it a change.
            case verifyAtSource
            /// Looks unchanged, but its copy was damaged or missing when it was last read. It is copied again,
            /// and only a difference to what was backed up makes it a change.
            case repair(isMissing: Bool)
        }

        public let path: RelativePath
        public let facts: FileFacts
        public let change: Change
        /// What `Current` holds at this path. It has ended already if the item is new.
        public let previous: Catalog.Entry?
        /// Copies that must leave `Current` right before this item is published, in this order.
        /// Includes `previous` if a folder takes the place of something else or the other way round.
        /// Also contains old spellings of the same name, which the destination may treat as equal.
        public internal(set) var clearFirst: [Catalog.Entry] = []
        /// One of these copies, if it has the contents of this item. So nothing has to come from the source.
        public internal(set) var movedFrom: Catalog.Entry?

        /// The scan alone does not count it as a change.
        var isPresumedUnchanged: Bool {
            switch change {
            case .verifyAtSource, .repair: true
            case .new, .changed, .kindChanged: false
            }
        }
        var isRepair: Bool { if case .repair = change { true } else { false } }

        public var needsDownload: Bool { facts.kind == .file && facts.isOffloaded }
    }

    public enum DeletionBlock: Hashable, Sendable {
        case incompleteScan
        case sourceMissing
        case sourceEmpty
        /// Another folder or volume is there now, or its identity is unknown.
        case sourceReplaced
    }

    public struct OutOfScope: Sendable {
        public enum Reason: Hashable, Sendable {
            case skipped(SkipReason)
            /// The folder became a file that exists only in iCloud and may not be downloaded.
            case onlineOnly
            /// The folder is gone, but something in it stays backed up.
            case holdsOthers
        }

        public let entry: Catalog.Entry
        public let reason: Reason
    }

    public struct Blocked: Sendable {
        public enum Reason: Hashable, Sendable {
            /// The destination may treat both names as one.
            case sameName(as: RelativePath)
            /// Something has to make room first, but nothing may be deleted.
            case needsDeletion(DeletionBlock)
            /// Something that left the scope is in the way.
            case outOfScopeInTheWay
            /// The folder above is blocked.
            case insideBlockedFolder
        }

        public let item: Item
        public let reason: Reason
    }

    public struct Skipped: Hashable, Sendable {
        public let path: RelativePath
        public let reason: SkipReason
    }

    public struct Unreadable: Hashable, Sendable {
        /// Empty for the source itself.
        public let path: RelativePath?
        public let errno: Int32
    }

    // MARK: Numbers

    public struct Total: Hashable, Sendable {
        /// Includes links.
        public var files = 0
        public var folders = 0
        /// Contents of files.
        public var bytes: Int64 = 0

        public init(files: Int = 0, folders: Int = 0, bytes: Int64 = 0) { (self.files, self.folders, self.bytes) = (files, folders, bytes) }

        public var count: Int { files + folders }

        mutating func add(_ kind: FileKind, size: Int64) {
            if kind == .folder { folders += 1 } else { files += 1 }
            if kind == .file { bytes += size }
        }

        mutating func add(_ entry: Catalog.Entry) { add(entry.version.kind, size: entry.version.size) }

        static func += (left: inout Total, right: Total) {
            left.files += right.files
            left.folders += right.folders
            left.bytes += right.bytes
        }
    }

    public struct Summary: Hashable, Sendable {
        /// Without blocked items and without files skipped because they exist only in iCloud.
        public var new = Total()
        /// Includes changes of kind.
        public var changed = Total()
        /// Files whose copies only get another place in the backup.
        public var moved = Total()
        public var toVerify = Total()
        /// Unchanged files whose copies are damaged or missing.
        public var toRepair = Total()
        public var unchanged = Total()
        /// New and changed files whose contents have to come from iCloud. Also counted in `new` and
        /// `changed`, unless the preset skips them.
        public var onlineOnly = Total()
        /// Presumably removed at the source.
        public var removed = Total()
        public var outOfScope = Total()
        public var unconfirmed = Total()
        public var blocked = Total()
        /// Files and folders left out by a rule. An excluded folder counts once, and what it contains
        /// is unknown, because the scan does not enter it.
        public var excludedItems = 0
        public var excludedBytes: Int64?

        static func += (left: inout Summary, right: Summary) {
            left.new += right.new
            left.changed += right.changed
            left.moved += right.moved
            left.toVerify += right.toVerify
            left.toRepair += right.toRepair
            left.unchanged += right.unchanged
            left.onlineOnly += right.onlineOnly
            left.removed += right.removed
            left.outOfScope += right.outOfScope
            left.unconfirmed += right.unconfirmed
            left.blocked += right.blocked
            left.excludedItems += right.excludedItems
        }
    }

    /// How much of `Current` a run would replace or remove, for the protection rules. Items to verify
    /// are not included, because only their checksum tells whether they changed.
    public struct Extent: Hashable, Sendable {
        /// Backed up before and still in scope. Without the rest, a large folder that was excluded
        /// later would hide the loss of a small one.
        public var previous = Total()
        /// Everything that leaves `Current` without a successor at its path.
        public var removals = Total()
        /// Files and links that get new contents. New times of folders do not count.
        public var replacements = Total()
        public var kindChanges = Total()
        /// The part of `removals` that has to make room for something else.
        public var clearances = Total()

        public var affected: Int { removals.count + replacements.count + kindChanges.count }
    }
}
