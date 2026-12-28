/// A copy that is about to be deleted.
///
/// The catalog stops offering the version first, then the exported catalog does, and only then the file goes.
/// So wherever a cleanup is interrupted, no catalog offers a version that is gone. What is left over stays
/// listed until the next cleanup deletes it.
struct Removal: Sendable {
    let entry: Catalog.Entry
    /// Where the copy was. The entry itself says `removed`.
    let location: Catalog.Location
    /// Another version has this place by now, so the file there must stay.
    let isPlaceTaken: Bool
}

extension Catalog {
    /// Marks versions as removed and lists their copies for deletion. Those that still belong to the present
    /// state end with a run of their own. The dropped runs are not offered any more.
    func beginRemoval(of entries: [Entry.ID], dropping runs: [Run.ID]) throws {
        try database.transaction {
            if let latest = try latestRun(), latest.status == .running { throw CatalogError.runStillOpen(latest.id) }
            for run in runs { try database.run("UPDATE run SET is_dropped = 1 WHERE id = ?", [run]) }
            var upkeep: Run.ID?
            for entry in entries {
                guard let found = try self.entry(entry), found.location != .removed else { throw CatalogError.unknownEntry(entry) }
                if found.endRun == nil, upkeep == nil { upkeep = try addUpkeepRun().id }
                try database.run("INSERT INTO removal VALUES (?, ?, ?)", [entry, found.location.area, found.location.run])
                try database.run(
                    "UPDATE entry SET end_run = ifnull(end_run, ?), area = 3, area_run = NULL WHERE id = ?", [upkeep, entry])
            }
        }
    }

    func removals() throws -> [Removal] {
        try database.query("""
            SELECT \(Entry.columns), from_area, from_run, EXISTS (
              SELECT 1 FROM entry other
              WHERE other.source_id = entry.source_id AND other.parent = entry.parent AND other.name = entry.name
                AND other.area = from_area AND other.area_run IS from_run
            ) FROM removal JOIN entry ON id = entry_id
            """) { row in
                let entry = try Entry(row)
                guard let location = Location(area: row.int(Entry.columnCount), run: row.optionalInt(Entry.columnCount + 1)) else {
                    throw CatalogError.damaged("removal \(entry.id)")
                }
                return Removal(entry: entry, location: location, isPlaceTaken: row.int(Entry.columnCount + 2) != 0)
            }
    }

    func finishRemovals(of entries: [Entry.ID]) throws {
        try database.transaction {
            for entry in entries { try database.run("DELETE FROM removal WHERE entry_id = ?", [entry]) }
        }
    }
}

extension DestinationStore {
    enum RemovalResult: Sendable {
        /// Also if it was gone already.
        case gone
        /// Something else is there now.
        case changed
        case failed(DestinationError)
    }

    /// Deletes a copy, but only if it is still the one the catalog knew. Throws only what concerns the whole set.
    func removeCopy(
        _ version: Catalog.Version, at place: DestinationPlace, checkpoint: () throws -> Void
    ) throws -> RemovalResult {
        try requireClaim()
        do {
            if try look(at: place) == nil { return .gone }
            guard try has(version, at: place, checkpoint: checkpoint) else { return .changed }
            try root.remove(path(place), for: place)
            return .gone
        } catch let error as DestinationError {
            switch error {
            case .linkInPath: return .changed
            case .failed(.some, _): return .failed(error)
            default: throw error
            }
        }
    }
}
