import Foundation

public enum CatalogImportError: Error, Hashable {
    /// This Mac already has a catalog for the set. Replacing it has to be asked for.
    case catalogExists
    /// The destination has no copy of the catalog that is complete and undamaged. The files are still
    /// readable in Finder.
    case noUsableCatalog
    /// Someone changed the backup set during the import. Trying again helps.
    case changedMeanwhile
}

/// What an import has found.
public struct ImportReport: Sendable {
    /// The newest state the imported copy can show.
    public internal(set) var newestState: Catalog.Run?
    /// The names of the backed up sources. A preset that continues the set has to use the same ones.
    public internal(set) var sources: [Catalog.Source] = []
    /// Copies of the catalog that were damaged, newest first. An older one was used instead.
    public internal(set) var damagedCopies: [String] = []
    /// The destination had changes that the imported copy did not know. Every file was looked at.
    public internal(set) var wasOutdated = false
    /// Runs that left traces but are not in the catalog. Their states cannot be shown.
    public internal(set) var unknownRuns: [Catalog.Run] = []
    /// Versions that were found at another place than the catalog said.
    public internal(set) var relocated = 0
    /// Versions of unknown runs whose journal still described them.
    public internal(set) var recovered = 0
    /// Versions that are not there any more. Earlier states show them as removed.
    public internal(set) var lost: [Catalog.Entry] = []
}

/// Brings the catalog of a backup set from the destination to this Mac, for example to a new one.
///
/// Unless another Mac's claim is taken over, nothing is changed at the destination. A run that was
/// interrupted is evaluated from its journal and the files, not finished. The next run copies what is missing.
public struct CatalogImport: Sendable {
    private let location: BackupSetLocation
    private let writer: Writer
    private let seen: WriterRecord?
    private let replacing: Bool
    private let stallLimit = RunCoordinator.stallLimit
    private let control = IOThreadPool(name: "Glider import", threads: 1)

    /// - `takingOver` is the record from `DestinationError.heldByAnotherMac`, after the user has seen it and
    ///   decided to take over. The other Mac cannot write to the set from then on.
    /// - `replacingCatalog` allows replacing a catalog that this Mac has. It is kept next to the new one.
    public init(
        _ location: BackupSetLocation, writer: Writer, takingOver seen: WriterRecord? = nil, replacingCatalog: Bool = false
    ) {
        self.location = location
        self.writer = writer
        self.seen = seen
        replacing = replacingCatalog
    }

    public func run() async throws -> ImportReport {
        try FileManager.default.createDirectory(at: location.catalogFolder, withIntermediateDirectories: true)
        let lock = try location.lockForWriting(), readers = try location.lockOutReaders()
        defer {
            lock.release()
            readers.release()
        }
        guard replacing || !FileManager.default.fileExists(atPath: location.catalogFile.path) else {
            throw CatalogImportError.catalogExists
        }
        let store = try await onControl { _ in
            let store = try location.openStore()
            if let held = try store.currentWriter(), held.writer.macID != writer.macID {
                guard held == seen else { throw DestinationError.heldByAnotherMac(held) }
                try store.claim(as: writer, takingOver: held)
            }
            return store
        }
        let evidence = try await onControl { _ in try Evidence(store) }

        let draft = location.catalogFile.appendingPathExtension("import")
        Self.remove(draft)
        defer { Self.remove(draft) }
        let (catalog, damaged) = try await newestUsable(evidence, in: store, draft)
        var report = ImportReport()
        report.newestState = try await catalog.finishedRuns().first
        report.damagedCopies = damaged
        try await Reconciliation(store: store, catalog: catalog, evidence: evidence, stallLimit: stallLimit).run(&report)
        report.sources = try await catalog.sources()

        guard try await onControl({ _ in try Evidence(store) }) == evidence else { throw CatalogImportError.changedMeanwhile }
        try await catalog.prepareForMove()
        try replaceCatalog(with: draft)
        return report
    }

    private func onControl<Value: Sendable>(_ work: @escaping @Sendable (IOJob) throws -> Value) async throws -> Value {
        try await control.run(stallLimit: stallLimit, work)
    }

    // MARK: Choosing a copy

    /// The first copy that is complete. Its checksum has to match, and what it contains has to make sense.
    private func newestUsable(
        _ evidence: Evidence, in store: DestinationStore, _ draft: URL
    ) async throws -> (catalog: Catalog, damaged: [String]) {
        var damaged: [String] = []
        for candidate in evidence.candidates {
            do {
                try await onControl { job in
                    Self.remove(draft)
                    guard FileManager.default.createFile(atPath: draft.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    let file = try FileHandle(forWritingTo: draft)
                    let sha256 = try store.readCatalog(candidate.name, checkpoint: job.checkpoint) { try file.write(contentsOf: $0) }
                    try file.close()
                    if let expected = candidate.sha256, expected != sha256.hex { throw CatalogError.damaged(candidate.name) }
                }
                let catalog = try Catalog(at: draft)
                try await catalog.validate()
                return (catalog, damaged)
            } catch let error where Self.meansDamage(error) {
                damaged.append(candidate.name)
            }
        }
        throw CatalogImportError.noUsableCatalog
    }

    private static func meansDamage(_ error: any Error) -> Bool {
        switch error {
        case CatalogError.damaged, CatalogError.notACatalog, is SQLiteError, DestinationError.failed: true
        default: false
        }
    }

    // MARK: Replacing

    private static let suffixes = ["", "-wal", "-shm"]

    private static func remove(_ database: URL) {
        for suffix in suffixes { try? FileManager.default.removeItem(atPath: database.path + suffix) }
    }

    /// After a crash in between, this Mac has no catalog, and the import has to be repeated.
    private func replaceCatalog(with draft: URL) throws {
        let files = FileManager.default, file = location.catalogFile
        // Its entries may have other numbers.
        try? files.removeItem(at: location.checkRecord)
        let old = file.appendingPathExtension("replaced")
        if files.fileExists(atPath: file.path) {
            Self.remove(old)
            for suffix in Self.suffixes where files.fileExists(atPath: file.path + suffix) {
                try files.moveItem(atPath: file.path + suffix, toPath: old.path + suffix)
            }
        }
        // A log of another database would be applied to the new one.
        Self.remove(file)
        try files.moveItem(at: draft, to: file)
    }
}

/// Everything at the destination that tells about runs, without the files themselves.
private struct Evidence: Hashable, Sendable {
    struct Candidate: Hashable, Sendable {
        let name: String
        /// Unknown if there is no pointer. Then only the contents can tell whether the copy is whole.
        let sha256: String?
    }

    /// Empty if it is missing or damaged.
    let pointer: CatalogPointer?
    let files: [String]
    let journals: [String]
    /// Folders in `Versions` and `Deleted` that a run has made.
    let folders: [String]
    let writer: WriterRecord?

    init(_ store: DestinationStore) throws {
        pointer = try store.readableCatalogPointer()
        files = try store.catalogFiles().sorted()
        journals = try Journal.runs(in: store).sorted()
        folders = try Set(["Versions", "Deleted"].flatMap { try store.root.names(in: RelativePath($0)) ?? [] })
            .filter { Self.date(of: $0) != nil }.sorted()
        writer = try store.currentWriter()
    }

    /// Newest first. Files the pointer does not name may be incomplete, so they only count without it.
    var candidates: [Candidate] {
        if let pointer { return pointer.generations.map { .init(name: $0.file, sha256: $0.sha256) } }
        return files.sorted { Self.numbers(in: $0) > Self.numbers(in: $1) }.map { .init(name: $0, sha256: nil) }
    }

    /// The highest number any run is known to have had.
    var highestRun: Int64 {
        ((pointer?.generations.map(\.run.number) ?? []) + files.map { Self.numbers(in: $0).run }).max() ?? 0
    }

    /// `12-2.sqlite` is newer than `12.sqlite`.
    private static func numbers(in file: String) -> (run: Int64, copy: Int64) {
        let parts = file.dropLast(".sqlite".count).split(separator: "-").map { Int64($0) ?? 0 }
        return (parts.first ?? 0, parts.count > 1 ? parts[1] : 1)
    }

    /// Reads names such as `2026-12-28_180000-2F83`.
    static func date(of folder: String) -> Date? {
        guard folder.wholeMatch(of: /\d{4}-\d\d-\d\d_\d{6}-[0-9A-F]{4}/) != nil else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd_HHmmss"
        return format.date(from: String(folder.dropLast(5)))
    }
}

/// Compares an imported catalog with the destination if there is any sign that it is older.
///
/// Every version is looked for where it could be. A version whose size, time and name match is taken as
/// found, and one that is nowhere is recorded as removed. Files nobody knows are left alone.
private struct Reconciliation: Sendable {
    /// A version that an unknown run has made, according to its journal.
    private struct Published: Sendable {
        let version: Catalog.Version
        let run: Catalog.Run.ID
    }
    private struct Item: Hashable, Sendable {
        let source: Catalog.Source.ID
        let path: RelativePath
    }
    private enum Finding: Sendable {
        case unchanged
        case at(Catalog.Location)
    }

    let store: DestinationStore
    let catalog: Catalog
    let evidence: Evidence
    let stallLimit: Duration

    func run(_ report: inout ImportReport) async throws {
        let known = try await catalog.runsByFolder()
        let newest = evidence.pointer?.generations.first
        var marks: [String: RunMark?] = [:]
        for name in evidence.folders + evidence.journals where known[name] == nil { marks[name] = .some(nil) }
        for generation in evidence.pointer?.generations ?? [] where known[generation.run.folderName] == nil {
            marks[generation.run.folderName] = generation.run
        }
        let pool = IOThreadPool(name: "Glider import", threads: ConcurrencyLimits.small.start)
        var journals: [String: [Journal.Batch]] = [:]
        for name in evidence.journals where known[name] == nil {
            let (mark, batches) = try await pool.run(stallLimit: stallLimit) { _ in try Journal.contents(of: name, in: store) }
            if let mark, mark.folderName == name { marks[name] = mark }
            journals[name] = batches
        }

        try await catalog.reserveRuns(through: evidence.highestRun)
        let isNewest: Bool = if let newest { try await catalog.hasExport(newest.id) } else { false }
        guard !isNewest || !marks.isEmpty else { return }
        report.wasOutdated = true

        // By number where it is known, and the names of the others start with the date.
        let strategy = try await catalog.latestRun()?.strategy ?? .versioned
        var unknown: [Catalog.Run] = []
        for (name, mark) in marks.sorted(by: { $0.key < $1.key }) {
            let started = mark.map { Date(milliseconds: $0.startedAt) } ?? Evidence.date(of: name) ?? .distantPast
            try await unknown.append(catalog.addLostRun(
                number: mark?.number, uuid: mark?.uuid ?? UUID(), folderName: name, startedAt: started, strategy: mark?.strategy ?? strategy))
        }
        report.unknownRuns = unknown
        let published = try await self.published(journals, unknown)
        try await compare(published, unknown, pool, &report)
        if let pointer = evidence.pointer { for generation in pointer.generations { try await catalog.addExport(generation.id) } }
    }

    /// Everything the journals say was copied, by path and newest first.
    private func published(_ journals: [String: [Journal.Batch]], _ unknown: [Catalog.Run]) async throws -> [Item: [Published]] {
        var found: [Item: [Published]] = [:]
        for run in unknown.reversed() {
            for step in (journals[run.folderName] ?? []).flatMap(\.steps).reversed() {
                guard case .copy(let copy) = step.content, copy.version.path == step.path else { continue }
                let source = try await catalog.registerSource(folderName: step.source.description, volumeID: nil, rootID: nil).id
                found[Item(source: source, path: step.path), default: []].append(.init(version: copy.version, run: run.id))
            }
        }
        return found
    }

    private func compare(
        _ published: [Item: [Published]], _ unknown: [Catalog.Run], _ pool: IOThreadPool, _ report: inout ImportReport
    ) async throws {
        let places = try await CopyPlaces(catalog)
        let entries = try await catalog.copies()
        let findings = try await concurrently(entries) { entry in
            let rivals = published[Item(source: entry.sourceID, path: entry.path)] ?? []
            return try await (entry, pool.run(stallLimit: stallLimit) { job in
                let path = places.fullPath(of: entry)
                // Another version of the same path can have the same size and time.
                let reading = rivals.contains { $0.version.destination == entry.version.destination }
                if try store.has(entry.version, at: places.place(of: entry)!, reading: reading, checkpoint: job.checkpoint) {
                    return Finding.unchanged
                }
                let isCurrent = entry.location == .current
                for run in unknown where isCurrent {
                    for location in [Catalog.Location.versions(run.id), .deleted(run.id)] {
                        let place = places.place(location, path)!
                        if try store.has(entry.version, at: place, reading: reading, checkpoint: job.checkpoint) { return .at(location) }
                    }
                }
                return .at(.removed)
            })
        }

        var taken: [Item: Set<Catalog.Location>] = [:]
        var moved: [(entry: Catalog.Entry.ID, location: Catalog.Location)] = []
        for (entry, finding) in findings {
            let item = Item(source: entry.sourceID, path: entry.path)
            switch finding {
            case .unchanged: taken[item, default: []].insert(entry.location)
            case .at(let location):
                moved.append((entry.id, location))
                if location == .removed { report.lost.append(entry) } else {
                    report.relocated += 1
                    taken[item, default: []].insert(location)
                }
            }
        }
        report.lost.sort { ($0.sourceID, $0.path) < ($1.sourceID, $1.path) }
        // Lost copies end with a run of their own. Nobody knows which one has removed them.
        try await catalog.relocate(moved)

        let found = try await concurrently(Array(published)) { [taken] item, versions in
            try await pool.run(stallLimit: stallLimit) { job in
                let path = places.sources[item.source].map { $0.appending(item.path) } ?? item.path
                var taken = taken[item] ?? [], found: [(Published, Item, Catalog.Location)] = []
                for published in versions {
                    let later = unknown.filter { $0.id >= published.run }
                    let locations = [Catalog.Location.current] + later.flatMap { [.versions($0.id), .deleted($0.id)] }
                    let reading = versions.count { $0.version.destination == published.version.destination } > 1
                    for location in locations where !taken.contains(location) {
                        let place = places.place(location, path)!
                        guard try store.has(published.version, at: place, reading: reading, checkpoint: job.checkpoint) else { continue }
                        taken.insert(location)
                        found.append((published, item, location))
                        break
                    }
                }
                return found
            }
        }
        // Older versions first, because a higher number means a newer version.
        for (version, item, location) in found.flatMap({ $0.reversed() }) {
            try await catalog.addFound(version.version, source: item.source, firstRun: version.run, at: location)
            report.recovered += 1
        }
    }
}

extension Catalog {
    /// Fails unless the file is a sound catalog with exactly the expected tables. It may come from anyone who
    /// can write to the destination.
    func validate() throws {
        let problems = try database.query("PRAGMA integrity_check(1)") { $0.text(0) }
        guard problems == ["ok"] else { throw CatalogError.damaged(problems.first ?? "") }
        guard try database.query("PRAGMA foreign_key_check", map: { $0.text(0) }).isEmpty else {
            throw CatalogError.damaged("references")
        }
        let schema = "SELECT ifnull(sql, name) FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY name"
        let fresh = try SQLiteConnection.inMemory()
        for step in Self.migrations { try fresh.execute(step) }
        guard try database.query(schema, map: { $0.text(0) }) == fresh.query(schema, map: { $0.text(0) }) else {
            throw CatalogError.damaged("schema")
        }
        // Reading a row checks it. A name with a slash could lead anywhere.
        _ = try database.query("SELECT \(Entry.columns) FROM entry") { _ = try Entry($0) }
        for source in try sources() {
            guard let path = try? RelativePath(source.folderName), path.components.count == 1 else {
                throw CatalogError.damaged("source \(source.id)")
            }
        }
        for run in try runsByFolder().values {
            guard run.status != .running, let path = try? RelativePath(run.folderName), path.components.count == 1 else {
                throw CatalogError.damaged("run \(run.id)")
            }
            _ = try omissions(in: run.id)
        }
    }

    /// Makes the database a single file. Nothing may be written afterwards.
    func prepareForMove() throws {
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode = DELETE")
    }

    /// The next run gets a higher number than this.
    func reserveRuns(through number: Run.ID) throws {
        try database.transaction {
            try database.run("INSERT INTO sqlite_sequence (name, seq) SELECT 'run', 0 WHERE NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'run')")
            try database.run("UPDATE sqlite_sequence SET seq = max(seq, ?) WHERE name = 'run'", [number])
        }
    }

    /// Adds a run that nobody can reconstruct. It counts as failed, so its state is never offered.
    func addLostRun(number: Run.ID?, uuid: UUID, folderName: String, startedAt: Date, strategy: Strategy) throws -> Run {
        let next = try max(number ?? 0, (latestRun()?.id ?? 0) + 1)
        try database.run("""
            INSERT INTO run (id, uuid, started_at, status, folder_name, strategy) VALUES (?, ?, ?, 'failed', ?, ?)
            """, [next, uuid.uuidString, startedAt.milliseconds, folderName, strategy.rawValue])
        return try run(next)!
    }

    /// Every version that has a copy at the destination.
    func copies(withFolders: Bool = false) throws -> [Entry] {
        try database.query(
            "SELECT \(Entry.columns) FROM entry WHERE area <> 3 AND (? = 1 OR kind <> 1)", [Int64(withFolders ? 1 : 0)],
            map: Entry.init)
    }

    /// Records where copies are now. Those that were still open end with the run that has moved them.
    func relocate(_ entries: [(entry: Entry.ID, location: Location)]) throws {
        guard !entries.isEmpty else { return }
        try database.transaction {
            let upkeep = try entries.contains { $0.location == .removed } ? addUpkeepRun().id : nil
            for (entry, location) in entries {
                try database.run(
                    "UPDATE entry SET end_run = ifnull(end_run, ?), area = ?, area_run = ? WHERE id = ?",
                    [location.run ?? upkeep, location.area, location.run, entry])
            }
        }
    }

    /// Adds a version of a lost run. If it has left `Current`, it ends with the run that has moved it.
    func addFound(_ version: Version, source: Source.ID, firstRun: Run.ID, at location: Location) throws {
        try database.transaction {
            if location == .current {
                // The folder that was at this path leaves no trace of its own.
                let (parent, name) = Self.split(version.path)
                try database.run("""
                    UPDATE entry SET end_run = ifnull(end_run, ?), area = 3
                    WHERE source_id = ? AND parent = ? AND name = ? AND area = 0 AND kind = 1
                    """, [firstRun, source, parent, name])
            }
            try insert(version, source: source, run: firstRun, endRun: location.run, location: location)
        }
    }

    /// Stands for a change that no backup has made. Needs a transaction.
    func addUpkeepRun(at date: Date = .now) throws -> Run {
        let uuid = UUID(), last = try latestRun()
        try database.run("""
            INSERT INTO run (uuid, started_at, finished_at, status, folder_name, strategy, is_backup) VALUES (?, ?, ?, 'canceled', ?, ?, 0)
            """, [
                uuid.uuidString, date.milliseconds, date.milliseconds, Self.folderName(date: date, uuid: uuid, timeZone: .current),
                (last?.strategy ?? .versioned).rawValue,
            ])
        return try latestRun()!
    }
}
