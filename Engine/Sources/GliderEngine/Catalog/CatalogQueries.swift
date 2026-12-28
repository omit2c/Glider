extension Catalog {
    // MARK: Present

    /// Everything the last scan found, for comparison with the next one.
    public func openEntries(of source: Source.ID) throws -> [Entry] {
        try entries("WHERE source_id = ? AND area = 0 AND end_run IS NULL", [source])
    }

    public func openEntry(at path: RelativePath, source: Source.ID) throws -> Entry? {
        let (parent, name) = Self.split(path)
        return try entries(
            "WHERE source_id = ? AND parent = ? AND name = ? AND area = 0 AND end_run IS NULL",
            [source, parent, name]).first
    }

    /// Deleted at the source, but still in `Current`. Such a copy is in the way when its path
    /// reappears, or when a folder above it becomes a file.
    public func retainedEntries(of source: Source.ID) throws -> [Entry] {
        try entries("WHERE source_id = ? AND area = 0 AND end_run IS NOT NULL ORDER BY parent, name", [source])
    }

    // MARK: Time travel

    /// Runs whose state is recorded, newest first. Without those that retention has dropped.
    public func finishedRuns() throws -> [Run] {
        try database.query("SELECT \(Run.columns) FROM run WHERE \(Self.isFinished) ORDER BY id DESC", map: Run.init)
    }

    private static let isFinished = "status IN ('complete', 'omissions') AND is_dropped = 0"

    /// Runs that time travel can offer, newest first. Mirror and incremental presets keep only the last
    /// version of each file, so they promise nothing but the newest state.
    public func offeredRuns() throws -> [Run] {
        let runs = try finishedRuns()
        return runs.filter { $0.strategy == .versioned || $0.id == runs[0].id }
    }

    /// The state that no cleanup may touch.
    public func lastCompleteRun() throws -> Run? { try finishedRuns().first { $0.status == .complete } }

    /// Everything a finished run contains, including versions whose contents have been removed since.
    public func state(of run: Run.ID, source: Source.ID) throws -> [Entry] {
        try requireFinished(run)
        return try database.query(Self.stateQuery(oneLevel: false), [source, run], map: Entry.init)
    }

    /// One item with everything below it, as it was at the end of any run. Only a finished run also shows
    /// older versions in place of what it had to omit.
    func item(_ path: RelativePath, at run: Run.ID, source: Source.ID) throws -> [Entry] {
        let (parent, name) = Self.split(path)
        // Everything below a folder starts with its path and a slash, and "0" is the byte after the slash.
        let first = path.bytes + [RelativePath.slash], end = path.bytes + [RelativePath.slash + 1]
        return try database.query(
            Self.stateQuery(" AND (parent = ?3 AND name = ?4 OR parent = ?5 OR parent > ?6 AND parent < ?7)"),
            [source, run, parent, name, path.bytes, first, end], map: Entry.init)
    }

    public func entry(_ id: Entry.ID) throws -> Entry? { try entries("WHERE id = ?", [id]).first }

    /// The direct contents of one folder in a finished run, or of the source itself.
    public func folder(_ folder: RelativePath?, of run: Run.ID, source: Source.ID) throws -> [Entry] {
        try requireFinished(run)
        return try database.query(
            Self.stateQuery(oneLevel: true), [source, run, folder?.bytes ?? []], map: Entry.init)
    }

    /// Parameters are the source, the run and, for one level, the parent folder.
    static func stateQuery(oneLevel: Bool) -> String { stateQuery(oneLevel ? " AND parent = ?3" : "") }

    private static func stateQuery(_ part: String) -> String {
        """
        SELECT \(Entry.columns) FROM entry e
        WHERE source_id = ?1\(part) AND (
          (first_run <= ?2 AND (end_run IS NULL OR end_run > ?2))
          OR (
            id IN (SELECT fallback_entry FROM omission WHERE run_id = ?2 AND source_id = ?1)
            AND NOT EXISTS (
              SELECT 1 FROM entry other
              WHERE other.source_id = e.source_id AND other.parent = e.parent AND other.name = e.name
                AND other.first_run <= ?2 AND (other.end_run IS NULL OR other.end_run > ?2)
            )
          )
        )
        ORDER BY parent, name
        """
    }

    public func omissions(in run: Run.ID) throws -> [Omission] {
        try database.query("""
            SELECT source_id, path, reason, accepted, fallback_entry FROM omission
            WHERE run_id = ? ORDER BY source_id, path
            """, [run]) { row in
                guard let path = try? RelativePath(validating: row.blob(1)) else { throw CatalogError.damaged("run \(run)") }
                return Omission(
                    sourceID: row.int(0), path: path, reason: row.text(2),
                    isAccepted: row.int(3) != 0, fallback: row.optionalInt(4))
            }
    }

    /// Every recorded version of a path, newest first.
    public func history(of path: RelativePath, source: Source.ID) throws -> [Entry] {
        let (parent, name) = Self.split(path)
        return try entries(
            "WHERE source_id = ? AND parent = ? AND name = ? ORDER BY first_run DESC, id DESC", [source, parent, name])
    }

    /// What can still be shown for a file that a run could not back up: its newest version whose contents
    /// are kept.
    public func newestVersion(of path: RelativePath, source: Source.ID) throws -> Entry? {
        try history(of: path, source: source).first { $0.location != .removed && $0.version.kind != .folder }
    }

    /// The versions of a path that can still be restored, newest first.
    public func versions(of path: RelativePath, source: Source.ID) throws -> [PathVersion] {
        let runs = try Dictionary(uniqueKeysWithValues: runsByFolder().values.map { ($0.id, $0.startedAt) })
        return try history(of: path, source: source).filter { $0.location != .removed }.map { entry in
            PathVersion(entry: entry, backedUpAt: runs[entry.firstRun]!, endedAt: entry.endRun.map { runs[$0]! })
        }
    }

    /// The newest version that can still be restored, of every path that contains the text. Includes deleted
    /// ones, which have an `endRun`. Items whose own name matches come first.
    ///
    /// A deleted folder is found as long as something in it is kept.
    public func search(_ text: String, source: Source.ID? = nil, limit: Int = 500) throws -> [Entry] {
        guard !text.isEmpty else { return [] }
        let path = "CASE length(entry.parent) WHEN 0 THEN entry.name ELSE entry.parent || X'2F' || entry.name END"
        return try entries("""
            WHERE id IN (
              SELECT max(id) FROM entry WHERE (area <> 3 OR kind = 1) AND source_id = ifnull(?3, source_id)
              GROUP BY source_id, parent, name HAVING search_rank(parent, name, ?1) > 0
            ) AND (
              kind <> 1 OR end_run IS NULL OR EXISTS (
                SELECT 1 FROM entry inside
                WHERE inside.source_id = entry.source_id AND inside.area <> 3 AND inside.kind <> 1 AND (
                  inside.parent = CAST(\(path) AS BLOB)
                  OR inside.parent > CAST(\(path) || X'2F' AS BLOB) AND inside.parent < CAST(\(path) || X'30' AS BLOB)
                )
              )
            )
            ORDER BY search_rank(parent, name, ?1) DESC, parent, name LIMIT ?2
            """, [SearchText.fold(Array(text.utf8)), Int64(limit), source])
    }

    // MARK: Retention

    /// Archived versions that none of these runs needs. The last complete run is always protected.
    ///
    /// `includingRetained` adds what was deleted at the source and is still in `Current`. A copy there that
    /// belongs to the present state is never offered.
    public func unneededVersions(protecting runs: Set<Run.ID>, includingRetained: Bool = false) throws -> [Entry] {
        try database.execute("CREATE TEMP TABLE IF NOT EXISTS protected (run INTEGER PRIMARY KEY)")
        return try database.transaction {
            try database.run("DELETE FROM protected")
            for run in runs { try database.run("INSERT INTO protected VALUES (?)", [run]) }
            try database.run("""
                INSERT OR IGNORE INTO protected SELECT id FROM run WHERE status = 'complete' ORDER BY id DESC LIMIT 1
                """)
            return try entries("""
                WHERE (area IN (1, 2) OR ? = 1 AND area = 0 AND end_run IS NOT NULL)
                  AND NOT EXISTS (SELECT 1 FROM protected WHERE run >= first_run AND run < end_run)
                  AND id NOT IN (
                    SELECT fallback_entry FROM omission JOIN protected ON run = run_id
                    WHERE fallback_entry IS NOT NULL
                  )
                ORDER BY source_id, parent, name, first_run
                """, [Int64(includingRetained ? 1 : 0)])
        }
    }

    // MARK: Helpers

    private func entries(_ clauses: String, _ values: [(any SQLiteBindable)?] = []) throws -> [Entry] {
        try database.query("SELECT \(Entry.columns) FROM entry \(clauses)", values, map: Entry.init)
    }

    private func requireFinished(_ run: Run.ID) throws {
        let finished = try database.exists(
            "SELECT 1 FROM run WHERE id = ? AND \(Self.isFinished)", [run])
        guard finished else { throw CatalogError.runNotFinished(run) }
    }
}
