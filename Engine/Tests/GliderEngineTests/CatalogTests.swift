import Foundation
import Testing
@testable import GliderEngine

@Suite struct CatalogTests {
    /// Removes the folder when the test ends.
    final class Folder {
        let url = FileManager.default.temporaryDirectory.appending(path: "catalog-\(UUID().uuidString)")
        var file: URL { url.appending(path: "catalog.sqlite") }
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    let folder: Folder
    let catalog: Catalog
    let source: Catalog.Source.ID

    init() async throws {
        folder = try Folder()
        catalog = try Catalog(at: folder.file)
        source = try await catalog.registerSource(folderName: "Documents", volumeID: "V", rootID: "R").id
    }

    // MARK: Helpers

    func path(_ string: String) throws -> RelativePath { try RelativePath(string) }

    /// `content` stands in for the file's contents.
    func file(_ path: RelativePath, _ content: UInt8 = 1) -> Catalog.Version {
        Catalog.Version(
            path: path, facts: facts(.file, size: Int64(content)),
            sha256: Array(repeating: content, count: 32),
            destination: .init(size: Int64(content), modifiedNanoseconds: 7))
    }

    func file(_ string: String, _ content: UInt8 = 1) throws -> Catalog.Version { try file(path(string), content) }

    func directory(_ string: String) throws -> Catalog.Version {
        try Catalog.Version(path: path(string), facts: facts(.folder, size: 0))
    }

    func facts(_ kind: FileKind, size: Int64) -> FileFacts {
        FileFacts(
            kind: kind, size: size, modifiedNanoseconds: 1_700_000_000_123_456_789, statusChangedNanoseconds: 5,
            inode: .max, mode: 0o644, isOffloaded: false)
    }

    @discardableResult
    func run(
        _ status: Catalog.Run.Status = .complete, _ changes: (Int64) throws -> [Catalog.Change] = { _ in [] }
    ) async throws -> Int64 {
        let run = try await catalog.beginRun().id
        try await catalog.record(changes(run), source: source, run: run)
        try await catalog.finishRun(run, status: status)
        return run
    }

    /// Path and stand-in content of a run's files.
    func files(in run: Int64) async throws -> [String: UInt8] {
        let files = try await catalog.state(of: run, source: source).filter { $0.version.kind == .file }
        return Dictionary(uniqueKeysWithValues: files.map { ($0.path.description, $0.version.sha256![0]) })
    }

    // MARK: Runs and states

    @Test func restoresTheThreeExampleStates() async throws {
        let monday = try await run { _ in try [.added(file("A", 1)), .added(file("B", 1))] }
        let tuesday = try await run { run in
            try [.replaced(file("A", 2), previous: .versions(run)), .added(file("C", 1))]
        }
        let wednesday = try await run { run in try [.deleted(path("B"), to: .deleted(run))] }

        #expect(try await files(in: monday) == ["A": 1, "B": 1])
        #expect(try await files(in: tuesday) == ["A": 2, "B": 1, "C": 1])
        #expect(try await files(in: wednesday) == ["A": 2, "C": 1])

        let history = try await catalog.history(of: path("A"), source: source)
        #expect(history.map(\.location) == [.current, .versions(tuesday)])
        #expect(history.map(\.endRun) == [nil, tuesday])
        #expect(try await catalog.openEntry(at: path("B"), source: source) == nil)
        #expect(try await catalog.history(of: path("B"), source: source).map(\.location) == [.deleted(wednesday)])
    }

    @Test func canceledRunCountsTowardsTheNextFinishedOne() async throws {
        let monday = try await run { _ in try [.added(file("A", 1)), .added(file("B", 1))] }
        let canceled = try await run(.canceled) { run in
            try [.replaced(file("A", 2), previous: .versions(run)), .added(file("C", 1)), .deleted(path("B"), to: .deleted(run))]
        }
        let failed = try await run(.failed)
        let tuesday = try await run(.omissions) { run in try [.replaced(file("A", 3), previous: .versions(run))] }

        #expect(try await files(in: monday) == ["A": 1, "B": 1])
        #expect(try await files(in: tuesday) == ["A": 3, "C": 1])
        #expect(try await catalog.finishedRuns().map(\.id) == [tuesday, monday])
        #expect(try await catalog.latestRun()?.id == tuesday)
        for unfinished in [canceled, failed] {
            await #expect(throws: CatalogError.runNotFinished(unfinished)) {
                try await catalog.state(of: unfinished, source: source)
            }
        }
    }

    @Test func runNumbersAreNeverReused() async throws {
        let first = try await run()
        let second = try await run(.canceled)
        #expect(second > first)
        try SQLiteConnection(at: folder.file).run("DELETE FROM run WHERE id = ?", [second])
        #expect(try await run() > second)
    }

    @Test func onlyOneRunIsOpenAndOnlyItAcceptsChanges() async throws {
        let open = try await catalog.beginRun(at: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        #expect(open.folderName == "1970-01-01_000000-\(open.uuid.uuidString.prefix(4))")
        await #expect(throws: CatalogError.runStillOpen(open.id)) { try await catalog.beginRun() }

        try await catalog.finishRun(open.id, status: .complete)
        await #expect(throws: CatalogError.runNotOpen(open.id)) {
            try await catalog.record([.added(file("A"))], source: source, run: open.id)
        }
        await #expect(throws: CatalogError.runNotOpen(open.id)) {
            try await catalog.finishRun(open.id, status: .failed)
        }
    }

    @Test func failedBatchLeavesNothingBehind() async throws {
        let run = try await catalog.beginRun().id, missing = try path("missing")
        await #expect(throws: CatalogError.nothingInCurrent(missing)) {
            try await catalog.record(
                [.added(file("A")), .deleted(missing, to: .deleted(run))], source: source, run: run)
        }
        #expect(try await catalog.openEntries(of: source).isEmpty)
    }

    // MARK: Strategies

    @Test func recreatedPathGetsItsOwnVersion() async throws {
        let first = try await run { _ in try [.added(file("A", 1))] }
        let second = try await run { run in try [.deleted(path("A"), to: .deleted(run))] }
        let third = try await run { _ in try [.added(file("A", 2))] }

        #expect(try await files(in: first) == ["A": 1])
        #expect(try await files(in: second) == [:])
        #expect(try await files(in: third) == ["A": 2])
    }

    @Test func fileBecomesFolderAndBack() async throws {
        let first = try await run { _ in try [.added(file("X", 1))] }
        let second = try await run { run in
            try [.replaced(directory("X"), previous: .versions(run)), .added(file("X/a", 2))]
        }
        let third = try await run { run in
            try [.deleted(path("X/a"), to: .deleted(run)), .replaced(file("X", 3), previous: .versions(run))]
        }

        #expect(try await files(in: first) == ["X": 1])
        #expect(try await files(in: second) == ["X/a": 2])
        #expect(try await catalog.folder(nil, of: second, source: source).map(\.version.kind) == [.folder])
        #expect(try await files(in: third) == ["X": 3])
    }

    @Test func incrementalKeepsTheLastCopyUntilThePathReappears() async throws {
        try await run { _ in try [.added(file("A", 1)), .added(file("B", 1))] }
        let deletion = try await run { _ in try [.deleted(path("A"), to: .current)] }

        #expect(try await files(in: deletion) == ["B": 1])
        #expect(try await catalog.openEntry(at: path("A"), source: source) == nil)
        let retained = try await catalog.retainedEntries(of: source)
        #expect(retained.map(\.path) == [try path("A")])
        #expect(retained.map(\.location) == [.current])
        #expect(try await catalog.unneededVersions(protecting: []).isEmpty)

        // The old copy still occupies the place, so the catalog insists on knowing where it goes.
        let run = try await catalog.beginRun().id
        await #expect(throws: SQLiteError.self) {
            try await catalog.record([.added(file("A", 2))], source: source, run: run)
        }
        try await catalog.record([.replaced(file("A", 2), previous: .removed)], source: source, run: run)
        try await catalog.finishRun(run, status: .complete)

        #expect(try await files(in: run) == ["A": 2, "B": 1])
        #expect(try await catalog.retainedEntries(of: source).isEmpty)
        let history = try await catalog.history(of: path("A"), source: source)
        #expect(history.map(\.location) == [.current, .removed])
        #expect(history.map(\.endRun) == [nil, deletion])
    }

    @Test func ownDownloadsUpdateTheEntryInPlace() async throws {
        let run = try await run { _ in try [.added(file("A"))] }
        let next = try await catalog.beginRun().id
        try await catalog.record(
            [.sourceTouched(path("A"), inode: 9, statusChangedNanoseconds: 10, mode: 0o600)], source: source, run: next)
        let entry = try #require(try await catalog.openEntry(at: path("A"), source: source))
        #expect(entry.version.sourceInode == 9)
        #expect(entry.version.sourceStatusChangedNanoseconds == 10)
        #expect(entry.version.mode == 0o600)
        #expect(entry.firstRun == run)
    }

    // MARK: Paths

    @Test func keepsPathsByteExact() async throws {
        let composed = try path("caf\u{E9}/x"), decomposed = try path("cafe\u{301}/x")
        let invalid = try RelativePath(validating: [0x61, 0x2F, 0xFF, 0xFE])
        let versions = [file(composed, 1), file(decomposed, 2), file(invalid, 3)]
        let run = try await run { _ in versions.map { .added($0) } }

        for version in versions {
            #expect(try await catalog.openEntry(at: version.path, source: source)?.version == version)
        }
        #expect(try await Set(catalog.state(of: run, source: source).map(\.version)) == Set(versions))
        #expect(try await catalog.folder(path("caf\u{E9}"), of: run, source: source).map(\.path) == [composed])
        #expect(try await catalog.folder(path("a"), of: run, source: source).map(\.path) == [invalid])
    }

    @Test func listsOneFolderLevelThroughTheIndex() async throws {
        let run = try await run { _ in
            var changes: [Catalog.Change] = []
            for outer in 0..<100 {
                try changes.append(.added(directory("f\(outer)")))
                for inner in 0..<1_000 { try changes.append(.added(file("f\(outer)/\(inner)"))) }
            }
            return changes
        }
        #expect(try await catalog.openEntries(of: source).count == 100_100)
        #expect(try await catalog.folder(nil, of: run, source: source).count == 100)
        #expect(try await catalog.folder(path("f7"), of: run, source: source).count == 1_000)

        let plan = try SQLiteConnection(at: folder.file).query(
            "EXPLAIN QUERY PLAN " + Catalog.stateQuery(oneLevel: true), [source, run, Array("f7".utf8)]
        ) { $0.text(3) }
        #expect(plan.contains { $0.hasPrefix("SEARCH e USING INDEX entry_history (source_id=? AND parent=?") })
        #expect(!plan.contains { $0.contains("SCAN") || $0.contains("TEMP B-TREE") }, "\(plan)")
    }

    @Test func searchMatchesTheWayPeopleRead() async throws {
        let composed = "R\u{E9}sum\u{E9}.pdf", decomposed = "old/Re\u{301}sume\u{301}.pdf"
        try await run { _ in
            try [.added(file(composed)), .added(file(decomposed)), .added(file("RÉSUMÉ/notes")), .added(file("Other"))]
        }
        try await run { run in
            try [.deleted(path(decomposed), to: .deleted(run)), .replaced(file(composed, 2), previous: .versions(run))]
        }

        let found = try await catalog.search("r\u{E9}SUME\u{301}")
        // Matching names come before items that only sit inside a matching folder.
        #expect(try found.map(\.path) == [path(composed), path(decomposed), path("RÉSUMÉ/notes")])
        #expect(found.map(\.endRun) == [nil, 2, nil])
        #expect(try await catalog.search("old/r").map(\.path) == [try path(decomposed)])
        #expect(try await catalog.search("resume").isEmpty)
        #expect(try await catalog.search("").isEmpty)
        #expect(try await catalog.search("r\u{E9}sum\u{E9}", limit: 1).count == 1)
    }

    @Test func searchOffersOnlyWhatCanStillBeRestored() async throws {
        let first = try await run { _ in
            try [.added(directory("find")), .added(directory("find/find sub")), .added(file("find/find sub/x", 1)), .added(file("find me", 1)), .added(file("find too", 1))]
        }
        let second = try await run { run in
            try [.replaced(file("find me", 2), previous: .versions(run)), .deleted(path("find too"), to: .deleted(run)),
                 .deleted(path("find/find sub/x"), to: .deleted(run)), .deleted(path("find/find sub"), to: .removed), .deleted(path("find"), to: .removed)]
        }
        #expect(try await catalog.search("find").map(\.path.description) == ["find", "find me", "find too", "find/find sub", "find/find sub/x"])

        // Nothing leads to contents that are gone, and an older version takes the place of a newer one.
        let third = try await run { run in try [.replaced(file("find me", 3), previous: .versions(run))] }
        for name in ["find too", "find/find sub/x"] {
            try await catalog.move(catalog.history(of: path(name), source: source).map(\.id), to: .removed)
        }
        #expect(try await catalog.search("find").map(\.path.description) == ["find me"])
        try await run { run in try [.deleted(path("find me"), to: .removed)] }
        let found = try #require(try await catalog.search("find", source: source).first)
        #expect(found.version.size == 2 && found.endRun == third)
        #expect(try await catalog.search("find", source: source + 1).isEmpty)

        let versions = try await catalog.versions(of: path("find me"), source: source)
        #expect(versions.map(\.entry.version.size) == [2, 1])
        let dates = try await [first, second, third].asyncMap { try await catalog.run($0)!.startedAt }
        #expect(versions.map(\.backedUpAt) == [dates[1], dates[0]])
        #expect(versions.map(\.endedAt) == [dates[2], dates[1]])
    }

    // MARK: Omissions and retention

    @Test func omissionShowsTheOlderVersion() async throws {
        try await run { _ in try [.added(file("open", 1)), .added(file("back", 1))] }
        let deletion = try await run { run in try [.deleted(path("back"), to: .deleted(run))] }
        let old = try #require(try await catalog.history(of: path("back"), source: source).first)
        let open = try #require(try await catalog.openEntry(at: path("open"), source: source))

        // `back` is at the source again but cannot be read, and neither can `open` and `new`.
        let run = try await catalog.beginRun().id
        let omissions = try [("back", old.id), ("new", nil), ("open", open.id)].map { name, fallback in
            try Catalog.Omission(
                sourceID: source, path: path(name), reason: "unreadable", isAccepted: name == "new", fallback: fallback)
        }
        try await catalog.record(omissions, run: run)
        await #expect(throws: CatalogError.wrongFallback(old.id)) {
            var wrong = omissions[1]
            wrong.fallback = old.id
            try await catalog.record([wrong], run: run)
        }
        try await catalog.finishRun(run, status: .omissions)

        #expect(try await catalog.omissions(in: run) == omissions)
        #expect(try await files(in: run) == ["open": 1, "back": 1])
        #expect(try await catalog.folder(nil, of: run, source: source).map(\.id) == [old.id, open.id])
        #expect(try await files(in: deletion) == ["open": 1])

        let last = try await self.run()
        #expect(try await catalog.unneededVersions(protecting: [run, last]).isEmpty)
        #expect(try await catalog.unneededVersions(protecting: [last]).map(\.id) == [old.id])
    }

    @Test func successfulRetrySettlesTheOmission() async throws {
        let run = try await catalog.beginRun().id
        let omission = try Catalog.Omission(sourceID: source, path: path("A"), reason: "busy", isAccepted: false)
        try await catalog.record([omission], run: run)
        try await catalog.record([.added(file("A"))], source: source, run: run)
        #expect(try await catalog.omissions(in: run).isEmpty)
    }

    @Test func offersOnlyVersionsNoProtectedRunNeeds() async throws {
        let first = try await run { _ in try [.added(file("A", 1)), .added(file("B", 1))] }
        let second = try await run { run in try [.replaced(file("A", 2), previous: .versions(run))] }
        // Never part of a finished state.
        try await run(.canceled) { run in try [.replaced(file("A", 3), previous: .versions(run))] }
        let fourth = try await run { run in
            try [.replaced(file("A", 4), previous: .versions(run)), .deleted(path("B"), to: .deleted(run))]
        }

        func unneeded(_ runs: Set<Int64>) async throws -> [String] {
            try await catalog.unneededVersions(protecting: runs).map { "\($0.path)\($0.version.size)" }.sorted()
        }
        #expect(try await unneeded([first, second, fourth]) == ["A3"])
        #expect(try await unneeded([second, fourth]) == ["A1", "A3"])
        #expect(try await unneeded([first, fourth]) == ["A2", "A3"])
        #expect(try await unneeded([]) == ["A1", "A2", "A3", "B1"])

        // A canceled run after the last complete one must not put that state at risk.
        try await run(.canceled) { run in try [.replaced(file("A", 5), previous: .versions(run))] }
        #expect(try await unneeded([]) == ["A1", "A2", "A3", "B1"])

        try await catalog.move(catalog.unneededVersions(protecting: [fourth]).map(\.id), to: .removed)
        #expect(try await unneeded([fourth]).isEmpty)
        #expect(try await catalog.state(of: first, source: source).map(\.location) == [.removed, .removed])
        #expect(try await files(in: fourth) == ["A": 4])
    }

    // MARK: Opening

    @Test func sourceKeepsItsFirstIdentity() async throws {
        let again = try await catalog.registerSource(folderName: "Documents", volumeID: "other", rootID: nil)
        #expect(again == Catalog.Source(id: source, folderName: "Documents", volumeID: "V", rootID: "R"))
        #expect(try await catalog.sources() == [again])
    }

    @Test func aSourceThatWasMissingGetsItsIdentityLater() async throws {
        let missing = try await catalog.registerSource(folderName: "Later", volumeID: nil, rootID: nil)
        #expect(missing.rootID == nil)
        let found = try await catalog.registerSource(folderName: "Later", volumeID: "V", rootID: "R")
        #expect(found == Catalog.Source(id: missing.id, folderName: "Later", volumeID: "V", rootID: "R"))
        #expect(try await catalog.registerSource(folderName: "Later", volumeID: "V", rootID: "other") == found)
    }

    @Test func upgradesACatalogOfTheFirstFormat() async throws {
        let url = folder.url.appending(path: "first.sqlite")
        try SQLiteConnection(at: url).execute(Catalog.migrations[0] + """
            PRAGMA user_version = 1;
            INSERT INTO source VALUES (1, 'Documents', 'V', 'R');
            INSERT INTO run (id, uuid, started_at, finished_at, status, folder_name, strategy)
              VALUES (1, '\(UUID().uuidString)', 1, 2, 'complete', 'first', 'versioned');
            INSERT INTO entry (id, source_id, parent, name, kind, size, mtime_ns, mode, sha256, source_inode, source_ctime_ns, dest_size,
              dest_mtime_ns, first_run, area) VALUES (1, 1, x'', x'41', 0, 4, 5, 420, randomblob(32), 6, 7, 4, 5, 1, 0);
            """)
        let old = try Catalog(at: url)
        let entry = try #require(try await old.entry(1))
        #expect(entry.path == (try path("A")) && entry.version.createdNanoseconds == nil && entry.version.finderFlags == nil)
        try await old.validate()
        let run = try await old.beginRun()
        try await old.record([.sourceTouched(
            path("A"), inode: 6, statusChangedNanoseconds: 8, mode: 420, createdNanoseconds: 9, finderFlags: .locked)], source: 1, run: run.id)
        let new = try #require(try await Catalog(at: url).entry(1))
        #expect(new.version.createdNanoseconds == 9 && new.version.finderFlags == .locked)
    }

    /// A run of an older Glider may have been interrupted just before the update.
    @Test func readsChangesThatAnOlderGliderHasWritten() throws {
        var version = try file("A")
        version.createdNanoseconds = 1
        version.finderFlags = .hidden
        let changes: [Catalog.Change] = [
            .added(version),
            .sourceTouched(try path("A"), inode: 1, statusChangedNanoseconds: 2, mode: 3, createdNanoseconds: 4, finderFlags: .locked),
        ]
        func withoutNewValues(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(withoutNewValues) }
            guard let object = value as? [String: Any] else { return value }
            return object.filter { !["createdNanoseconds", "finderFlags"].contains($0.key) }.mapValues(withoutNewValues)
        }
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(changes))
        let old = try JSONDecoder().decode([Catalog.Change].self, from: JSONSerialization.data(withJSONObject: withoutNewValues(json)))
        version.createdNanoseconds = nil
        version.finderFlags = nil
        #expect(try old == [.added(version), .sourceTouched(path("A"), inode: 1, statusChangedNanoseconds: 2, mode: 3)])
    }

    @Test func refusesNewerFormatsAndForeignDatabases() throws {
        let newer = folder.url.appending(path: "newer.sqlite")
        try SQLiteConnection(at: newer).execute("CREATE TABLE future (x); PRAGMA user_version = 99")
        let before = try Data(contentsOf: newer)
        #expect(throws: CatalogError.newerFormat(99)) { try Catalog(at: newer) }
        #expect(try Data(contentsOf: newer) == before)

        let foreign = folder.url.appending(path: "foreign.sqlite")
        try SQLiteConnection(at: foreign).execute("CREATE TABLE photo (x)")
        #expect(throws: CatalogError.notACatalog) { try Catalog(at: foreign) }

        let text = folder.url.appending(path: "text.sqlite")
        try Data(repeating: 0x41, count: 5_000).write(to: text)
        #expect { try Catalog(at: text) } throws: { ($0 as? SQLiteError)?.code == 26 }
    }

    @Test func forgetsAnUncommittedTransactionAfterACrash() async throws {
        let run = try await run { _ in try [.added(file("A"))] }

        // A tiny cache forces unfinished work into the log file, as a large batch would.
        let writer = try SQLiteConnection(at: folder.file)
        try writer.execute("PRAGMA cache_size = 1; PRAGMA cache_spill = ON; BEGIN IMMEDIATE")
        for number in 0..<20_000 {
            try writer.run("INSERT INTO source (folder_name) VALUES (?)", ["unfinished \(number)"])
        }
        let copy = folder.url.appending(path: "crashed.sqlite")
        for suffix in ["", "-wal"] {
            try FileManager.default.copyItem(atPath: folder.file.path + suffix, toPath: copy.path + suffix)
        }
        let log = try Data(contentsOf: URL(filePath: copy.path + "-wal"))
        #expect(log.range(of: Data("unfinished 1".utf8)) != nil)

        let reopened = try Catalog(at: copy)
        #expect(try await reopened.sources().map(\.folderName) == ["Documents"])
        #expect(try await reopened.state(of: run, source: source).map(\.path) == [try path("A")])
        #expect(try await reopened.beginRun().id == run + 1)
    }
}

extension Array {
    fileprivate func asyncMap<Result>(_ body: (Element) async throws -> Result) async rethrows -> [Result] {
        var results: [Result] = []
        for element in self { try await results.append(body(element)) }
        return results
    }
}
