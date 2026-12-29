import Foundation

public enum CatalogError: Error, Equatable {
    case notACatalog
    case newerFormat(Int64)
    case damaged(String)
    case runStillOpen(Catalog.Run.ID)
    case runNotOpen(Catalog.Run.ID)
    case runNotFinished(Catalog.Run.ID)
    /// There was no run yet.
    case nothingToExport
    case nothingInCurrent(RelativePath)
    case unknownEntry(Catalog.Entry.ID)
    case wrongFallback(Catalog.Entry.ID)
}

extension Catalog {
    public struct Source: Identifiable, Hashable, Sendable {
        public let id: Int64
        public let folderName: String
        public let volumeID: String?
        public let rootID: String?
    }

    public struct Run: Identifiable, Hashable, Sendable {
        public enum Status: String, Sendable { case running, complete, omissions, failed, canceled }

        public let id: Int64
        public let uuid: UUID
        public let startedAt: Date
        public let finishedAt: Date?
        public let status: Status
        /// Names the run's folder in `Versions` and `Deleted`.
        public let folderName: String
        public let strategy: Strategy
        /// The number of the last batch in the journal whose results are recorded here.
        public let journalBatch: Int
        /// False for changes without a backup, such as a cleanup. They are never a state of their own.
        public let isBackup: Bool
    }

    /// Where the contents of a version are. The run names the subfolder.
    ///
    /// Folders have no contents to move. Their entry alone is enough to restore them from any place.
    public enum Location: Hashable, Sendable, Codable {
        case current
        case versions(Run.ID)
        case deleted(Run.ID)
        case removed
    }

    /// One item as it was backed up.
    public struct Version: Hashable, Sendable, Codable {
        /// Size and time of the copy, to notice outside changes.
        public struct Destination: Hashable, Sendable, Codable {
            public var size: Int64
            public var modifiedNanoseconds: Int64

            public init(size: Int64, modifiedNanoseconds: Int64) {
                self.size = size
                self.modifiedNanoseconds = modifiedNanoseconds
            }
        }

        public var path: RelativePath
        public var kind: FileKind
        public var size: Int64
        public var modifiedNanoseconds: Int64
        public var mode: UInt16
        /// Required for files.
        public var sha256: [UInt8]?
        /// Required for links.
        public var linkTarget: [UInt8]?
        /// Covers names and values of the extended attributes, such as Finder tags. Empty without any.
        public var attributesSHA256: [UInt8]?
        public var sourceInode: UInt64
        public var sourceStatusChangedNanoseconds: Int64
        public var destination: Destination?
        /// Empty if the volume had none, or if an older Glider has backed this up.
        public var createdNanoseconds: Int64?
        /// Only here and never on the copy, because Glider could not move a locked one. Empty if unknown.
        public var finderFlags: FinderFlags?

        public init(
            path: RelativePath, facts: FileFacts, sha256: [UInt8]? = nil, linkTarget: [UInt8]? = nil,
            attributesSHA256: [UInt8]? = nil, destination: Destination? = nil
        ) {
            self.path = path
            kind = facts.kind
            size = facts.size
            modifiedNanoseconds = facts.modifiedNanoseconds
            mode = facts.mode
            self.sha256 = sha256
            self.linkTarget = linkTarget
            self.attributesSHA256 = attributesSHA256
            sourceInode = facts.inode
            sourceStatusChangedNanoseconds = facts.statusChangedNanoseconds
            self.destination = destination
            createdNanoseconds = facts.createdNanoseconds
            finderFlags = facts.finderFlags
        }
    }

    /// A version together with the runs it belongs to.
    public struct Entry: Identifiable, Hashable, Sendable {
        public let id: Int64
        public let sourceID: Source.ID
        public let version: Version
        public let firstRun: Run.ID
        /// The first run that no longer contains this version. Empty while the entry is open.
        public let endRun: Run.ID?
        public let location: Location

        public var path: RelativePath { version.path }
    }

    /// A version of a path with its dates, for a list of versions.
    public struct PathVersion: Identifiable, Hashable, Sendable {
        public let entry: Entry
        /// When the run started that has backed up these contents.
        public let backedUpAt: Date
        /// When the run started that has replaced or removed them. Empty while they are current.
        public let endedAt: Date?

        public var id: Entry.ID { entry.id }
    }

    public enum Change: Hashable, Sendable, Codable {
        /// The path has no copy in `Current` yet.
        case added(Version)
        /// The version takes the place of the copy in `Current`, which may belong to an entry that has
        /// already ended. `previous` says where that copy went.
        case replaced(Version, previous: Location)
        /// Gone at the source. Incremental presets pass `.current`, because their copy stays. A folder that
        /// still has open entries in it is left as it is, or nothing would lead to them any more.
        case deleted(RelativePath, to: Location)
        /// A new copy with the same contents took the place of a damaged or missing one. It stays the same
        /// version, so earlier states are whole again, too.
        case repaired(Version)
        /// The copy of an ended entry went somewhere else.
        case moved(Entry.ID, to: Location)
        /// Inode, status change time, permissions, creation date or Finder flags are new, the contents are not.
        /// This makes no new version, so earlier states show the new permissions, too.
        case sourceTouched(
            RelativePath, inode: UInt64, statusChangedNanoseconds: Int64, mode: UInt16, createdNanoseconds: Int64? = nil,
            finderFlags: FinderFlags? = nil)
    }

    /// An item a run could not back up.
    public struct Omission: Hashable, Sendable {
        public var sourceID: Source.ID
        public var path: RelativePath
        public var reason: String
        public var isAccepted: Bool
        /// An older version of the same path that the run's state shows instead.
        public var fallback: Entry.ID?

        public init(
            sourceID: Source.ID, path: RelativePath, reason: String, isAccepted: Bool, fallback: Entry.ID? = nil
        ) {
            self.sourceID = sourceID
            self.path = path
            self.reason = reason
            self.isAccepted = isAccepted
            self.fallback = fallback
        }
    }
}

// MARK: Reading rows

extension Catalog.Source {
    static let columns = "id, folder_name, volume_id, root_id"

    init(_ row: SQLiteRow) {
        self.init(id: row.int(0), folderName: row.text(1), volumeID: row.optionalText(2), rootID: row.optionalText(3))
    }
}

extension Catalog.Run {
    static let columns = "id, uuid, started_at, finished_at, status, folder_name, strategy, journal_batch, is_backup"

    init(_ row: SQLiteRow) throws {
        guard let uuid = UUID(uuidString: row.text(1)), let status = Status(rawValue: row.text(4)),
              let strategy = Strategy(rawValue: row.text(6)) else {
            throw CatalogError.damaged("run \(row.int(0))")
        }
        self.init(
            id: row.int(0), uuid: uuid, startedAt: Date(milliseconds: row.int(2)),
            finishedAt: row.optionalInt(3).map(Date.init(milliseconds:)), status: status, folderName: row.text(5),
            strategy: strategy, journalBatch: Int(row.int(7)), isBackup: row.int(8) != 0)
    }
}

extension Catalog.Entry {
    static let columns = """
        id, source_id, parent, name, kind, size, mtime_ns, mode, sha256, link_target, \
        source_inode, source_ctime_ns, dest_size, dest_mtime_ns, first_run, end_run, area, area_run, \
        attributes_sha256, created_ns, finder_flags
        """
    /// Further columns of a query come after these.
    static let columnCount: Int32 = 21

    init(_ row: SQLiteRow) throws {
        guard let kind = FileKind(rawValue: Int(row.int(4))),
              let location = Catalog.Location(area: row.int(16), run: row.optionalInt(17))
        else { throw CatalogError.damaged("entry \(row.int(0))") }
        let facts = FileFacts(
            kind: kind, size: row.int(5), modifiedNanoseconds: row.int(6), statusChangedNanoseconds: row.int(11),
            inode: UInt64(bitPattern: row.int(10)), mode: UInt16(truncatingIfNeeded: row.int(7)), isOffloaded: false)
        // Never leads out of the backup, whoever wrote this catalog.
        guard let path = try? RelativePath(validating: Catalog.join(row.blob(2), row.blob(3))) else {
            throw CatalogError.damaged("entry \(row.int(0))")
        }
        var version = Catalog.Version(
            path: path, facts: facts,
            sha256: row.optionalBlob(8), linkTarget: row.optionalBlob(9), attributesSHA256: row.optionalBlob(18))
        if let size = row.optionalInt(12), let modified = row.optionalInt(13) {
            version.destination = .init(size: size, modifiedNanoseconds: modified)
        }
        version.createdNanoseconds = row.optionalInt(19)
        version.finderFlags = row.optionalInt(20).map { FinderFlags(rawValue: Int($0)) }
        self.init(
            id: row.int(0), sourceID: row.int(1), version: version, firstRun: row.int(14),
            endRun: row.optionalInt(15), location: location)
    }
}

extension Catalog.Change {
    static func sourceTouched(_ path: RelativePath, _ facts: FileFacts) -> Self {
        .sourceTouched(
            path, inode: facts.inode, statusChangedNanoseconds: facts.statusChangedNanoseconds, mode: facts.mode,
            createdNanoseconds: facts.createdNanoseconds, finderFlags: facts.finderFlags)
    }
}

extension Catalog.Location {
    var area: Int64 {
        switch self {
        case .current: 0
        case .versions: 1
        case .deleted: 2
        case .removed: 3
        }
    }

    var run: Catalog.Run.ID? {
        switch self {
        case .versions(let run), .deleted(let run): run
        case .current, .removed: nil
        }
    }

    init?(area: Int64, run: Catalog.Run.ID?) {
        switch (area, run) {
        case (0, nil): self = .current
        case (1, let run?): self = .versions(run)
        case (2, let run?): self = .deleted(run)
        case (3, nil): self = .removed
        default: return nil
        }
    }
}

extension Date {
    init(milliseconds: Int64) { self.init(timeIntervalSince1970: Double(milliseconds) / 1_000) }
    var milliseconds: Int64 { Int64((timeIntervalSince1970 * 1_000).rounded()) }
}
