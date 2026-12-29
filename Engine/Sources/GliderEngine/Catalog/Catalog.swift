import Foundation

/// Which version of which file belongs to which run, and where its contents are.
///
/// An actor is enough here: the database is always on a local disk and calls are short, so they do
/// not need a thread of their own. No method suspends, so nothing can slip into an open transaction.
public actor Catalog {
    let database: SQLiteConnection

    /// Opens the catalog or creates it. The file must be on a local volume.
    public init(at url: URL) throws {
        let database = try SQLiteConnection(at: url)
        // Checked before anything is written, so a refused file stays as it is.
        let format = try database.query("PRAGMA user_version") { $0.int(0) }[0]
        guard format <= Self.migrations.count else { throw CatalogError.newerFormat(format) }
        let isEmpty = try database.query("SELECT count(*) FROM sqlite_schema") { $0.int(0) } == [0]
        guard format > 0 || (format == 0 && isEmpty) else { throw CatalogError.notACatalog }

        // The journal at the destination is deleted once the catalog has its results. They must
        // survive a power failure from then on, which needs a full flush on macOS.
        try database.execute("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = FULL;
            PRAGMA fullfsync = ON;
            PRAGMA foreign_keys = ON;
            """)
        for next in Int(format)..<Self.migrations.count {
            try database.transaction {
                try database.execute(Self.migrations[next])
                try database.execute("PRAGMA user_version = \(next + 1)")
            }
        }
        self.database = database
    }

    // MARK: Sources

    /// Returns the stored source if the name is known. Its identity is not updated, so the caller can
    /// notice that a different folder is there now. Only a source that was missing so far gets one.
    public func registerSource(folderName: String, volumeID: String?, rootID: String?) throws -> Source {
        try database.run(
            """
            INSERT INTO source (folder_name, volume_id, root_id) VALUES (?, ?, ?)
            ON CONFLICT (folder_name) DO UPDATE SET volume_id = excluded.volume_id, root_id = excluded.root_id
            WHERE volume_id IS NULL AND root_id IS NULL
            """, [folderName, volumeID, rootID])
        return try database.query(
            "SELECT \(Source.columns) FROM source WHERE folder_name = ?", [folderName], map: Source.init)[0]
    }

    /// Takes the folder that is there now for the source from here on. Only the user can decide that.
    public func updateIdentity(of source: Source.ID, volumeID: String?, rootID: String?) throws {
        try database.run("UPDATE source SET volume_id = ?, root_id = ? WHERE id = ?", [volumeID, rootID, source])
    }

    public func sources() throws -> [Source] {
        try database.query("SELECT \(Source.columns) FROM source ORDER BY id", map: Source.init)
    }

    // MARK: Runs

    /// Fails while another run is open. After a crash, that run has to be recovered and finished first.
    public func beginRun(strategy: Strategy = .versioned, at date: Date = .now, timeZone: TimeZone = .current) throws -> Run {
        try database.transaction {
            if let open = try latestRun(), open.status == .running { throw CatalogError.runStillOpen(open.id) }
            let uuid = UUID()
            try database.run(
                "INSERT INTO run (uuid, started_at, status, folder_name, strategy) VALUES (?, ?, 'running', ?, ?)",
                [uuid.uuidString, date.milliseconds, Self.folderName(date: date, uuid: uuid, timeZone: timeZone), strategy.rawValue])
            return try latestRun()!
        }
    }

    public func finishRun(_ run: Run.ID, status: Run.Status, at date: Date = .now) throws {
        precondition(status != .running, "A finished run needs a final status")
        let changed = try database.run(
            "UPDATE run SET status = ?, finished_at = ? WHERE id = ? AND status = 'running'",
            [status.rawValue, date.milliseconds, run])
        guard changed == 1 else { throw CatalogError.runNotOpen(run) }
    }

    /// The last attempt, whatever became of it. Still `running` after a crash.
    public func latestRun() throws -> Run? {
        try database.query("SELECT \(Run.columns) FROM run ORDER BY id DESC LIMIT 1", map: Run.init).first
    }

    public func run(_ id: Run.ID) throws -> Run? {
        try database.query("SELECT \(Run.columns) FROM run WHERE id = ?", [id], map: Run.init).first
    }

    /// Every run, by the name of its folder at the destination.
    public func runsByFolder() throws -> [String: Run] {
        let runs = try database.query("SELECT \(Run.columns) FROM run", map: Run.init)
        return Dictionary(uniqueKeysWithValues: runs.map { ($0.folderName, $0) })
    }

    static func folderName(date: Date, uuid: UUID, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d_%02d%02d%02d-", parts.year!, parts.month!, parts.day!, parts.hour!,
            parts.minute!, parts.second!) + uuid.uuidString.prefix(4)
    }

    // MARK: Changes

    /// Records all changes in order, or none of them. Large batches are much faster than single changes.
    public func record(_ changes: [Change], source: Source.ID, run: Run.ID) throws {
        try database.transaction {
            try requireOpen(run)
            for change in changes { try apply(change, source: source, run: run) }
        }
    }

    /// Records the results of one batch of the journal, together with its number. After a crash, the
    /// number tells which batches are still missing here.
    public func record(_ changes: [(source: Source.ID, change: Change)], run: Run.ID, batch: Int) throws {
        try database.transaction {
            try requireOpen(run)
            for (source, change) in changes { try apply(change, source: source, run: run) }
            try database.run("UPDATE run SET journal_batch = ? WHERE id = ?", [Int64(batch), run])
        }
    }

    /// Records where the copies of ended entries went, for example `.removed` after a cleanup.
    public func move(_ entries: [Entry.ID], to location: Location) throws {
        try database.transaction {
            for entry in entries { try moveEntry(entry, to: location) }
        }
    }

    public func record(_ omissions: [Omission], run: Run.ID) throws {
        try database.transaction {
            try requireOpen(run)
            for omission in omissions {
                if let fallback = omission.fallback {
                    let (parent, name) = Self.split(omission.path)
                    let matches = try database.exists(
                        "SELECT 1 FROM entry WHERE id = ? AND source_id = ? AND parent = ? AND name = ?",
                        [fallback, omission.sourceID, parent, name])
                    guard matches else { throw CatalogError.wrongFallback(fallback) }
                }
                try database.run(
                    "INSERT OR REPLACE INTO omission VALUES (?, ?, ?, ?, ?, ?)",
                    [run, omission.sourceID, omission.path.bytes, omission.reason,
                     Int64(omission.isAccepted ? 1 : 0), omission.fallback])
            }
        }
    }

    private func requireOpen(_ run: Run.ID) throws {
        guard try database.exists("SELECT 1 FROM run WHERE id = ? AND status = 'running'", [run]) else {
            throw CatalogError.runNotOpen(run)
        }
    }

    private func apply(_ change: Change, source: Source.ID, run: Run.ID) throws {
        switch change {
        case .added(let version):
            try insert(version, source: source, run: run)

        case .replaced(let version, let previous):
            let (parent, name) = Self.split(version.path)
            // An entry that ended earlier keeps its end.
            let changed = try database.run("""
                UPDATE entry SET end_run = ifnull(end_run, ?), area = ?, area_run = ?
                WHERE source_id = ? AND parent = ? AND name = ? AND area = 0
                """, [run, previous.area, previous.run, source, parent, name])
            guard changed == 1 else { throw CatalogError.nothingInCurrent(version.path) }
            try insert(version, source: source, run: run)

        case .deleted(let path, let location):
            let (parent, name) = Self.split(path)
            let changed = try database.run("""
                UPDATE entry SET end_run = ?, area = ?, area_run = ?
                WHERE source_id = ? AND parent = ? AND name = ? AND area = 0 AND end_run IS NULL
                  AND NOT (kind = 1 AND EXISTS (
                    SELECT 1 FROM entry inside
                    WHERE inside.source_id = entry.source_id AND inside.parent = ? AND inside.area = 0 AND inside.end_run IS NULL
                  ))
                """, [run, location.area, location.run, source, parent, name, path.bytes])
            if changed == 1 { break }
            // Saying it twice changes nothing.
            let isKnown = try database.exists("""
                SELECT 1 FROM entry WHERE source_id = ? AND parent = ? AND name = ? AND (
                  area = 0 AND end_run IS NULL OR end_run = ? AND area = ? AND area_run IS ?)
                """, [source, parent, name, run, location.area, location.run])
            guard isKnown else { throw CatalogError.nothingInCurrent(path) }

        case .moved(let entry, let location):
            try moveEntry(entry, to: location)

        case .repaired(let version):
            let (parent, name) = Self.split(version.path)
            let changed = try database.run("""
                UPDATE entry SET dest_size = ?, dest_mtime_ns = ?
                WHERE source_id = ? AND parent = ? AND name = ? AND area = 0 AND end_run IS NULL AND sha256 IS ? AND link_target IS ?
                """, [
                    version.destination?.size, version.destination?.modifiedNanoseconds, source, parent, name, version.sha256, version.linkTarget,
                ])
            guard changed == 1 else { throw CatalogError.nothingInCurrent(version.path) }
            try apply(.sourceTouched(
                version.path, inode: version.sourceInode, statusChangedNanoseconds: version.sourceStatusChangedNanoseconds,
                mode: version.mode, createdNanoseconds: version.createdNanoseconds, finderFlags: version.finderFlags), source: source, run: run)
            try settleOmission(of: version.path, source: source, run: run)

        case .sourceTouched(let path, let inode, let statusChanged, let mode, let created, let flags):
            let (parent, name) = Self.split(path)
            let changed = try database.run("""
                UPDATE entry SET source_inode = ?, source_ctime_ns = ?, mode = ?,
                  created_ns = ifnull(?, created_ns), finder_flags = ifnull(?, finder_flags)
                WHERE source_id = ? AND parent = ? AND name = ? AND area = 0 AND end_run IS NULL
                """, [
                    Int64(bitPattern: inode), statusChanged, Int64(mode), created, flags.map { Int64($0.rawValue) }, source, parent, name,
                ])
            guard changed == 1 else { throw CatalogError.nothingInCurrent(path) }
        }
    }

    func insert(
        _ version: Version, source: Source.ID, run: Run.ID, endRun: Run.ID? = nil, location: Location = .current
    ) throws {
        let (parent, name) = Self.split(version.path)
        try database.run("""
            INSERT INTO entry (
              source_id, parent, name, kind, size, mtime_ns, mode, sha256, link_target,
              source_inode, source_ctime_ns, dest_size, dest_mtime_ns, first_run, attributes_sha256, end_run, area, area_run,
              created_ns, finder_flags
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                source, parent, name, Int64(version.kind.rawValue), version.size, version.modifiedNanoseconds,
                Int64(version.mode), version.sha256, version.linkTarget, Int64(bitPattern: version.sourceInode),
                version.sourceStatusChangedNanoseconds, version.destination?.size,
                version.destination?.modifiedNanoseconds, run, version.attributesSHA256, endRun, location.area,
                location.run, version.createdNanoseconds, version.finderFlags.map { Int64($0.rawValue) },
            ])
        try settleOmission(of: version.path, source: source, run: run)
    }

    /// A retry that succeeded settles the earlier omission.
    private func settleOmission(of path: RelativePath, source: Source.ID, run: Run.ID) throws {
        try database.run("DELETE FROM omission WHERE run_id = ? AND source_id = ? AND path = ?", [run, source, path.bytes])
    }

    /// Removed contents are gone for good, so such entries cannot move again.
    private func moveEntry(_ entry: Entry.ID, to location: Location) throws {
        let changed = try database.run(
            "UPDATE entry SET area = ?, area_run = ? WHERE id = ? AND end_run IS NOT NULL AND area <> 3",
            [location.area, location.run, entry])
        guard changed == 1 else { throw CatalogError.unknownEntry(entry) }
    }

    // MARK: Paths

    /// Stored in two parts, so that one index serves both a path's history and a folder's contents.
    static func split(_ path: RelativePath) -> (parent: [UInt8], name: [UInt8]) {
        guard let cut = path.bytes.lastIndex(of: RelativePath.slash) else { return ([], path.bytes) }
        return (Array(path.bytes[..<cut]), Array(path.bytes[(cut + 1)...]))
    }

    static func join(_ parent: [UInt8], _ name: [UInt8]) -> [UInt8] {
        parent.isEmpty ? name : parent + [RelativePath.slash] + name
    }
}
