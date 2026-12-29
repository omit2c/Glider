/// What one run has changed in the backup, compared with the state before it.
public struct RunChanges: Sendable {
    public enum Kind: Hashable, Sendable, CaseIterable { case added, changed, deleted }

    /// Everything, also what is not in `entries`.
    public internal(set) var totals: [Kind: ChangePlan.Total] = [:]
    /// By path, only the first ones of each kind. For a changed item it is the new version.
    public internal(set) var entries: [Kind: [Catalog.Entry]] = [:]
}

extension Catalog {
    /// Also for a run that failed or was stopped, as far as it got. Works for all strategies, because entries
    /// stay after their copies are gone. A folder with another date is no change, and a renamed item is deleted
    /// and added.
    public func changes(in run: Run.ID, limit: Int = 1_000) throws -> RunChanges {
        // A run that lost its connection may have replaced something twice. Only the last version counts.
        let isNew = "first_run = ?1 AND (end_run IS NULL OR end_run > ?1)"
        func other(_ condition: String) -> String {
            "SELECT 1 FROM entry o WHERE o.source_id = e.source_id AND o.parent = e.parent AND o.name = e.name AND \(condition)"
        }
        let before = "o.first_run < ?1 AND o.end_run = ?1", after = "o.first_run = ?1 AND (o.end_run IS NULL OR o.end_run > ?1)"
        let conditions: [(RunChanges.Kind, String)] = [
            (.added, "\(isNew) AND NOT EXISTS (\(other(before)))"),
            (.changed, "\(isNew) AND EXISTS (\(other("\(before) AND NOT (o.kind = 1 AND e.kind = 1)")))"),
            (.deleted, "first_run < ?1 AND end_run = ?1 AND NOT EXISTS (\(other(after)))"),
        ]
        var changes = RunChanges()
        for (kind, condition) in conditions {
            let total = try database.query("""
                SELECT count(*), ifnull(sum(kind = 1), 0), ifnull(sum(CASE kind WHEN 0 THEN size ELSE 0 END), 0) FROM entry e WHERE \(condition)
                """, [run]) { ChangePlan.Total(files: Int($0.int(0) - $0.int(1)), folders: Int($0.int(1)), bytes: $0.int(2)) }[0]
            guard total.count > 0 else { continue }
            changes.totals[kind] = total
            changes.entries[kind] = try database.query(
                "SELECT \(Entry.columns) FROM entry e WHERE \(condition) ORDER BY source_id, parent, name LIMIT ?2",
                [run, Int64(limit)], map: Entry.init)
        }
        return changes
    }
}
