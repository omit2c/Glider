import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// The copies of the catalog at the destination, and what another Mac can make of them.
@Suite(.timeLimit(.minutes(5))) struct CatalogExportTests {
    /// The example of the design. Returns the state of each day.
    private func threeDays(_ strategy: Strategy = .versioned) async throws -> (backup: BackupFixture, days: [Int64: [String: String]]) {
        let backup = try BackupFixture(strategy)
        var days: [Int64: [String: String]] = [:]
        func day(_ change: () throws -> Void) async throws {
            try change()
            let report = await backup.run()
            #expect(report.status == .complete)
            #expect(report.catalogExportFailure == nil)
            days[try #require(report.run)] = try backup.contents(of: backup.source)
        }
        try await day {
            try backup.write("A1", to: "A")
            try backup.write("B", to: "sub/B")
        }
        try await day {
            try backup.write("A 2", to: "A")
            try backup.write("C", to: "C")
        }
        try await day { try backup.remove("sub/B") }
        return (backup, days)
    }

    private func flip(_ file: URL) throws {
        var data = try Data(contentsOf: file)
        data[data.count / 2] ^= 0xFF
        try data.write(to: file)
    }

    // MARK: Export

    @Test func theTwoNewestCopiesStay() async throws {
        let (backup, _) = try await threeDays()
        #expect(try backup.exportNames() == ["2.sqlite", "3.sqlite", "current.json"])
        let store = try backup.location().openStore()
        let pointer = try #require(try store.catalogPointer())
        #expect(pointer.generations.map(\.file) == ["3.sqlite", "2.sqlite"])
        #expect(pointer.generations.map(\.run.number) == [3, 2])
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.catalogs.path).allSatisfy { !$0.hasSuffix(".export") })
        // Where the source is on this Mac is nobody's business.
        for name in try backup.exportNames() {
            let data = try Data(contentsOf: backup.exports.appending(path: name))
            for text in [backup.source.path, NSUserName(), NSHomeDirectory()] { #expect(data.range(of: Data(text.utf8)) == nil) }
        }
    }

    @Test func aFailedExportIsReportedAndDoesNotFailTheBackup() async throws {
        let (backup, days) = try await threeDays()
        try backup.write("D", to: "D")
        let failed = await backup.coordinator(hook: { if case .uploadingCatalog = $0 { throw DestinationError.full } }).run()
        #expect(failed.status == .complete)
        #expect(failed.failure == nil)
        #expect(failed.catalogExportFailure as? DestinationError == .full)
        #expect(try backup.contents(of: backup.set)[".glider/writer.json"] == nil)
        let last = try backup.contents(of: backup.source)

        // The fourth run cannot be shown, but its changes are noticed and kept.
        try backup.loseCatalog()
        let report = try await backup.importCatalog()
        #expect(report.wasOutdated)
        #expect(report.unknownRuns.map(\.id) == [4])
        #expect(report.recovered == 1)
        #expect(report.lost.isEmpty)
        for (run, state) in days { #expect(try await backup.state(of: run) == state) }
        let next = await backup.run()
        #expect(next.status == .complete)
        #expect(next.copied.count == 0)
        #expect(try await backup.state(of: #require(next.run)) == last)
        try await backup.requireConsistency()
    }

    @Test func theNextRunCatchesUpWithAFailedExport() async throws {
        let (backup, _) = try await threeDays()
        _ = await backup.coordinator(hook: { if case .catalogUploaded = $0 { throw DestinationError.connectionLost } }).run()
        #expect(try backup.contents(of: backup.set.appending(path: ".glider/journal")).count == 1)
        #expect(await backup.run().catalogExportFailure == nil)
        #expect(try backup.exportNames() == ["3.sqlite", "5.sqlite", "current.json"])
        try await backup.requireConsistency()
    }

    // MARK: Import

    @Test(arguments: Strategy.allCases) func aLostCatalogComesBack(_ strategy: Strategy) async throws {
        let (backup, days) = try await threeDays(strategy)
        var states: [Int64: [String: String]] = [:]
        for run in days.keys { states[run] = try await backup.state(of: run) }
        if strategy == .versioned { #expect(states == days) }
        try backup.loseCatalog()
        #expect(await backup.run().failure as? RunFailure == .missingCatalog)

        let report = try await backup.importCatalog()
        #expect(!report.wasOutdated)
        #expect(report.damagedCopies.isEmpty)
        #expect(report.newestState?.id == 3)
        #expect(report.sources.map(\.folderName) == ["S"])
        for run in days.keys { #expect(try await backup.state(of: run) == states[run]) }

        try backup.write("A, 3", to: "A")
        let next = await backup.run()
        #expect(next.status == .complete)
        #expect(next.run == 4)
        #expect(next.copied.files == 1)
        try await backup.requireConsistency()
    }

    @Test(arguments: Strategy.allCases) func aDamagedCopyIsReplacedByTheOlderOne(_ strategy: Strategy) async throws {
        let (backup, days) = try await threeDays(strategy)
        try backup.write("A, 4 is longer", to: "A")
        try backup.write("new", to: "new")
        try backup.remove("C")
        let fourth = try #require(await backup.run().run)
        try flip(backup.exports.appending(path: "4.sqlite"))
        try backup.loseCatalog()

        let report = try await backup.importCatalog()
        #expect(report.damagedCopies == ["4.sqlite"])
        #expect(report.wasOutdated)
        #expect(report.unknownRuns.map(\.id) == [fourth])
        #expect(report.newestState?.id == 3)
        if strategy == .versioned {
            #expect(report.lost.isEmpty)
            for (run, state) in days { #expect(try await backup.state(of: run) == state) }
        } else {
            // They keep only the last version, and the replaced one is not made up.
            #expect(report.lost.map(\.path).contains(path("A")))
            #expect(try await backup.state(of: 3)["A"] == "lost")
        }

        // What the lost run has copied is recognized by its contents.
        let next = await backup.run()
        #expect(next.status == .complete, "\(next.omissions)")
        #expect(try #require(next.run) > fourth)
        #expect(try await backup.state(of: #require(next.run)) == backup.contents(of: backup.source))
        try await backup.requireConsistency()
    }

    @Test func runNumbersStayUniqueWithoutAnyPointer() async throws {
        let (backup, days) = try await threeDays()
        try FileManager.default.removeItem(at: backup.exports.appending(path: "current.json"))
        try flip(backup.exports.appending(path: "3.sqlite"))
        // Without a checksum, only damage that SQLite notices counts.
        try Data("not a database".utf8).write(to: backup.exports.appending(path: "3.sqlite"))
        try backup.loseCatalog()
        let report = try await backup.importCatalog()
        #expect(report.damagedCopies == ["3.sqlite"])
        #expect(report.wasOutdated)
        #expect(try await backup.state(of: 2) == days[2])
        #expect(try #require(await backup.run().run) > 3)
        try await backup.requireConsistency()
    }

    @Test func withoutAnyUsableCopyNothingIsMadeUp() async throws {
        let (backup, _) = try await threeDays()
        for name in ["2.sqlite", "3.sqlite"] { try flip(backup.exports.appending(path: name)) }
        try backup.loseCatalog()
        await #expect(throws: CatalogImportError.noUsableCatalog) { try await backup.importCatalog() }
        #expect(await backup.run().failure as? RunFailure == .missingCatalog)
    }

    @Test func anExistingCatalogIsOnlyReplacedOnRequest() async throws {
        let (backup, days) = try await threeDays()
        await #expect(throws: CatalogImportError.catalogExists) { try await backup.importCatalog() }
        try await backup.importCatalog(replacing: true)
        #expect(try await backup.state(of: 1) == days[1])
        #expect(await backup.run().run == 4)
    }

    @Test func aRunKeepsTheImportOut() async throws {
        let (backup, _) = try await threeDays()
        let lock = try backup.location().lockForWriting()
        await #expect(throws: RunFailure.alreadyRunning) { try await backup.importCatalog(replacing: true) }
        lock.release()
    }

    // MARK: Interruptions

    @Test(arguments: [false, true], ["finished:1", "uploadingCatalog:1", "uploadingCatalog:2", "catalogUploaded:1", "catalogSwitched:1"])
    func aCrashDuringTheSwitchLeavesAValidCopy(_ isLost: Bool, _ point: String) async throws {
        let (backup, days) = try await threeDays()
        try backup.write("A, four", to: "A")
        try await backup.runUntilKilled(at: point)
        if isLost {
            try backup.loseCatalog()
            let report = try await backup.importCatalog()
            #expect(report.damagedCopies.isEmpty)
            #expect(report.lost.isEmpty)
            #expect(report.wasOutdated == (point != "catalogSwitched:1"))
        }
        for (run, state) in days { #expect(try await backup.state(of: run) == state, "\(point)") }
        let next = await backup.run()
        #expect(next.status == .complete)
        #expect(next.run == 5)
        #expect(next.copied.count == 0)
        #expect(try await backup.state(of: 5) == backup.contents(of: backup.source))
        try await backup.requireConsistency("\(point)")
    }

    /// The Mac breaks down in the middle of a run and takes its catalog with it.
    @Test(arguments: Strategy.allCases, [
        "staged:2", "journaled:1", "cleared:1", "published:1", "published:4", "moved:1", "recorded:1", "recorded:2", "finished:1",
    ]) func anInterruptedRunIsEvaluatedWithoutItsCatalog(_ strategy: Strategy, _ point: String) async throws {
        let backup = try BackupFixture(strategy)
        for name in ["same", "changed", "sub/changed", "deleted", "gone/a", "becomes folder", "becomes file/x"] {
            try backup.write("\(name), old", to: name)
        }
        #expect(await backup.run().status == .complete)
        let before = try backup.contents(of: backup.source)
        try backup.write("changed, new", to: "changed")
        try backup.write("changed too, new", to: "sub/changed")
        for name in ["deleted", "gone", "becomes folder", "becomes file"] { try backup.remove(name) }
        try backup.write("inside", to: "becomes folder/file")
        try backup.write("now a file", to: "becomes file")
        for index in 0..<4 { try backup.write("new \(index)", to: "new/\(index)") }
        try await backup.runUntilKilled(at: point)

        try backup.loseCatalog()
        let report = try await backup.importCatalog()
        #expect(report.newestState?.id == 1)
        if strategy == .versioned {
            #expect(report.lost.isEmpty)
            #expect(try await backup.state(of: 1) == before, "\(point)")
        } else {
            // Shows the old contents or says that they are gone.
            for (name, value) in try await backup.state(of: 1) { #expect(value == before[name] || value == "lost", "\(name) after \(point)") }
        }
        let next = await backup.run()
        #expect(next.status == .complete, "\(point): \(next.omissions) \(String(describing: next.failure))")
        #expect(try await backup.state(of: #require(next.run)) == backup.contents(of: backup.source))
        if strategy == .versioned { #expect(try await backup.state(of: 1) == before, "\(point)") }
        try await backup.requireConsistency("\(strategy), \(point)")
    }

    // MARK: Several Macs

    @Test func aSetThatAnotherMacHasClaimedNeedsATakeover() async throws {
        let (backup, days) = try await threeDays()
        try backup.write("A, four", to: "A")
        try await backup.runUntilKilled(at: "published:1")
        let other = Writer(macID: "other", macName: "Other")
        let catalogs = backup.root.appending(path: "other catalogs")
        let location = try BackupSetLocation(id: #require(backup.saved.backupSetID), destination: backup.location().destination, catalogFolder: catalogs)
        let before = try backup.contents(of: backup.set)

        let refused = await #expect(throws: DestinationError.self) { try await CatalogImport(location, writer: other).run() }
        guard case .heldByAnotherMac(let held)? = refused else { Issue.record("\(String(describing: refused))"); return }
        #expect(held.writer.macID == "mac")
        #expect(try backup.contents(of: backup.set) == before)

        _ = try await CatalogImport(location, writer: other, takingOver: held).run()
        let catalog = try location.openCatalog()
        #expect(try await catalog.finishedRuns().map(\.id) == [3, 2, 1])
        // The first Mac has lost the set until its user takes over again.
        guard case .heldByAnotherMac? = await backup.run().failure as? DestinationError else { Issue.record("not refused"); return }
        #expect(try await backup.state(of: 1) == days[1])
    }

    @Test func aMacWithAnOldCatalogNoticesThatAnotherOneHasContinued() async throws {
        let (backup, _) = try await threeDays()
        let own = backup.catalogs, aside = backup.root.appending(path: "aside")
        try FileManager.default.copyItem(at: own, to: aside)
        try backup.write("A, four", to: "A")
        #expect(await backup.run().status == .complete)
        let now = try backup.contents(of: backup.set)
        try FileManager.default.removeItem(at: own)
        try FileManager.default.moveItem(at: aside, to: own)

        try backup.write("A, five", to: "A")
        #expect(await backup.run().failure as? RunFailure == .outdatedCatalog)
        #expect(try backup.contents(of: backup.set).filter { !$0.key.hasPrefix(".glider") } == now.filter { !$0.key.hasPrefix(".glider") })
        try await backup.importCatalog(replacing: true)
        let next = await backup.run()
        #expect(next.status == .complete)
        #expect(next.run == 5)
        try await backup.requireConsistency()
    }

    // MARK: Prepared catalogs

    /// Changes the newest copy and makes its checksum match, like someone who can write to the share.
    private func forge(_ backup: BackupFixture, _ sql: String) throws {
        let file = backup.exports.appending(path: "3.sqlite")
        try SQLiteConnection(at: file).execute("PRAGMA ignore_check_constraints = ON; " + sql)
        try FileManager.default.removeItem(at: backup.exports.appending(path: "current.json"))
    }

    @Test(arguments: [
        "UPDATE entry SET name = CAST('../../evil' AS BLOB) WHERE id = 1", "UPDATE entry SET parent = CAST('/etc' AS BLOB) WHERE id = 1",
        "UPDATE source SET folder_name = '..'", "UPDATE run SET folder_name = '../x' WHERE id = 2",
        "CREATE TRIGGER t AFTER INSERT ON run BEGIN DELETE FROM entry; END", "UPDATE run SET status = 'running' WHERE id = 3",
    ]) func aPreparedCatalogIsRefused(_ sql: String) async throws {
        let (backup, _) = try await threeDays()
        try forge(backup, sql)
        try backup.loseCatalog()
        #expect(try await backup.importCatalog().damagedCopies == ["3.sqlite"])
    }
}
