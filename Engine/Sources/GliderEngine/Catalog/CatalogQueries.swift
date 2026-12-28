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

    /// Runs that time travel can offer, newest first.
    public func finishedRuns() throws -> [Run] {
        try database.query(
            "SELECT \(Run.columns) FROM run WHERE status IN ('complete', 'omissions') ORDER BY id DESC",
            map: Run.init)
    }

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

    /// The newest version of every path that contains the text, including deleted ones. Items whose own
    /// name matches come first.
    public func search(_ text: String, limit: Int = 500) throws -> [Entry] {
        guard !text.isEmpty else { return [] }
        return try entries("""
            WHERE id IN (
              SELECT max(id) FROM entry GROUP BY source_id, parent, name HAVING search_rank(parent, name, ?1) > 0
            )
            ORDER BY search_rank(parent, name, ?1) DESC, parent, name LIMIT ?2
            """, [SearchText.fold(Array(text.utf8)), Int64(limit)])
    }

    // MARK: Retention

    /// Archived versions that none of these runs needs. The last complete run is always protected, and
    /// copies in `Current` are never offered.
    public func unneededVersions(protecting runs: Set<Run.ID>) throws -> [Entry] {
        try database.execute("CREATE TEMP TABLE IF NOT EXISTS protected (run INTEGER PRIMARY KEY)")
        return try database.transaction {
            try database.run("DELETE FROM protected")
            for run in runs { try database.run("INSERT INTO protected VALUES (?)", [run]) }
            try database.run("""
                INSERT OR IGNORE INTO protected SELECT id FROM run WHERE status = 'complete' ORDER BY id DESC LIMIT 1
                """)
            return try entries("""
                WHERE area IN (1, 2)
                  AND NOT EXISTS (SELECT 1 FROM protected WHERE run >= first_run AND run < end_run)
                  AND id NOT IN (
                    SELECT fallback_entry FROM omission JOIN protected ON run = run_id
                    WHERE fallback_entry IS NOT NULL
                  )
                ORDER BY source_id, parent, name, first_run
                """)
        }
    }

    // MARK: Helpers

    private func entries(_ clauses: String, _ values: [(any SQLiteBindable)?] = []) throws -> [Entry] {
        try database.query("SELECT \(Entry.columns) FROM entry \(clauses)", values, map: Entry.init)
    }

    private func requireFinished(_ run: Run.ID) throws {
        let finished = try database.exists(
            "SELECT 1 FROM run WHERE id = ? AND status IN ('complete', 'omissions')", [run])
        guard finished else { throw CatalogError.runNotFinished(run) }
    }
}
