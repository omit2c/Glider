import Foundation
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(5))) struct CleanupTests {
    private static let month = CleanupAction.retention(Retention(days: 30))

    /// Four days with 20 days between them. The last one is today, so the first two are older than a month.
    private func fourDays(_ strategy: Strategy = .versioned) async throws -> (backup: BackupFixture, days: [Int64: [String: String]]) {
        let backup = try BackupFixture(strategy)
        var days: [Int64: [String: String]] = [:]
        func day(_ change: () throws -> Void) async throws {
            if backup.saved.backupSetID != nil { try backup.age(byDays: 20) }
            try change()
            let report = await backup.run()
            #expect(report.status == .complete)
            days[try #require(report.run)] = try backup.contents(of: backup.source)
        }
        try await day {
            try backup.write("A1", to: "A")
            try backup.write("B", to: "sub/B")
            try backup.write("K", to: "K")
        }
        try await day {
            try backup.write("A 2", to: "A")
            try backup.write("C", to: "C")
        }
        try await day {
            try backup.write("A  3", to: "A")
            try backup.remove("C")
        }
        try await day {
            try backup.write("A   4", to: "A")
            try backup.remove("sub")
        }
        return (backup, days)
    }

    /// The files in `Versions` or `Deleted`. A path can have several.
    private func archived(_ backup: BackupFixture, _ area: String) throws -> [String] {
        try backup.contents(of: backup.set.appending(path: area)).filter { $0.value != "folder" }
            .map { $0.key.split(separator: "/").dropFirst(2).joined(separator: "/") + " " + $0.value }.sorted()
    }

    private func requireSettled(_ backup: BackupFixture) async throws {
        try await backup.requireNothingOfferedIsGone()
        try await backup.requireConsistency()
        #expect(try await backup.catalog().removals().isEmpty)
        // The copy at the destination says the same.
        try backup.loseCatalog()
        #expect(try await !backup.importCatalog().wasOutdated)
        try await backup.requireNothingOfferedIsGone()
    }

    // MARK: Retention

    @Test func onlyWhatNoOfferedStateNeedsIsDeleted() async throws {
        let (backup, days) = try await fourDays()
        let plan = try await backup.cleanup().plan(Self.month)
        // Day 2 is what the files looked like a month ago, so it stays.
        #expect(plan.droppedRuns.map(\.id) == [1])
        #expect(plan.versions.map { "\($0.path) \($0.version.size)" } == ["A 2"])
        #expect(plan.total.files == 1 && plan.total.bytes == 2)
        #expect(plan.pause == nil)
        #expect(try archived(backup, "Versions").count == 3)

        let report = await try backup.cleanup().run(plan)
        #expect(report.failure == nil)
        #expect(report.removed.files == 1 && report.leftOver == 0 && report.leftAlone.isEmpty)
        #expect(try await backup.catalog().offeredRuns().map(\.id) == [4, 3, 2])
        await #expect(throws: CatalogError.runNotFinished(1)) { try await backup.state(of: 1) }
        for run in 2...4 as ClosedRange<Int64> { #expect(try await backup.state(of: run) == days[run]) }
        // Nothing is left of the folder of the second run.
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.set.appending(path: "Versions").path).count == 2)
        try await requireSettled(backup)
        #expect(try await backup.catalog().offeredRuns().map(\.id) == [4, 3, 2])
        for run in 2...4 as ClosedRange<Int64> { #expect(try await backup.state(of: run) == days[run]) }

        // Doing it again finds nothing, and backups go on.
        #expect(try await backup.cleanup().plan(Self.month).isEmpty)
        try backup.write("new", to: "sub/B")
        #expect(await backup.run().status == .complete)
        try await backup.requireConsistency()
    }

    @Test func theLastCompleteStateAlwaysSurvives() async throws {
        let (backup, days) = try await fourDays()
        try backup.age(byDays: 1_000)
        // A failed run moves files the last complete state needs.
        try backup.write("A    5", to: "A")
        try backup.write("later", to: "later")
        let failed = await backup.run { if case .recorded = $0 { throw DestinationError.full } }
        #expect(failed.status == .failed)
        #expect(try archived(backup, "Versions").contains("A file A   4"))
        #expect(try await backup.cleanup().plan(Self.month).pause == .lastRun(#require(try await backup.catalog().latestRun())))
        #expect(try await backup.cleanUp(Self.month).removed.files == 0)
        #expect(try await backup.state(of: 4) == days[4])

        let last = try #require(await backup.run().run)
        try backup.age(byDays: 1_000)
        try await backup.cleanUp(.retention(Retention(days: 1)))
        #expect(try await backup.catalog().offeredRuns().map(\.id) == [last])
        #expect(try await backup.state(of: last) == backup.contents(of: backup.source))
        #expect(try archived(backup, "Versions").isEmpty && archived(backup, "Deleted").isEmpty)
        try await requireSettled(backup)
    }

    @Test func withoutALimitEverythingStays() async throws {
        let (backup, days) = try await fourDays()
        try backup.age(byDays: 10_000)
        for retention in [Retention(), Retention(days: 0), Retention(days: -5)] {
            #expect(try await backup.cleanup().plan(.retention(retention)).isEmpty)
        }
        for (run, state) in days { #expect(try await backup.state(of: run) == state) }
    }

    @Test func omissionsPauseTheCleanup() async throws {
        let (backup, days) = try await fourDays()
        let locked = backup.source.appending(path: "K").path
        try backup.write("K 2", to: "K")
        chmod(locked, 0)
        let partial = await backup.run()
        #expect(partial.status == .omissions)
        let paused = try await backup.cleanup().plan(Self.month)
        #expect(paused.isEmpty)
        guard case .lastRun(let run) = paused.pause else { Issue.record("not paused"); return }
        #expect(run.id == partial.run)
        #expect(try await backup.cleanUp(Self.month).removed.files == 0)
        #expect(try await backup.state(of: 1) == days[1])

        chmod(locked, 0o644)
        #expect(await backup.run().status == .complete)
        let report = try await backup.cleanUp(Self.month)
        #expect(report.failure == nil && report.droppedRuns.map(\.id) == [1])
        try await requireSettled(backup)
    }

    @Test func aBackupSinceThePlanProtectsWhatItNeeds() async throws {
        let (backup, _) = try await fourDays()
        let service = try backup.cleanup(), plan = try await service.plan(Self.month)
        try backup.write("K 2", to: "K")
        chmod(backup.source.appending(path: "K").path, 0)
        #expect(await backup.run().status == .omissions)
        let report = await service.run(plan)
        #expect(report.failure == nil && report.removed.files == 0 && report.droppedRuns.isEmpty)
        chmod(backup.source.appending(path: "K").path, 0o644)
        #expect(await backup.run().status == .complete)

        // More could go by now, but only this was confirmed.
        try backup.age(byDays: 1_000)
        #expect(await backup.run().status == .complete)
        let second = await try backup.cleanup().run(plan)
        #expect(second.droppedRuns.map(\.id) == [1] && second.removed.files == 1)
        try await requireSettled(backup)
    }

    @Test func mirrorsGoByTheAgeOfDeletedFiles() async throws {
        let (backup, days) = try await fourDays(.mirror)
        #expect(try await backup.catalog().offeredRuns().map(\.id) == [4])
        #expect(try archived(backup, "Deleted") == ["C file C", "sub/B file B"])
        // C was deleted 20 days ago.
        #expect(try await backup.cleanup().plan(Self.month).isEmpty)
        let report = try await backup.cleanUp(.retention(Retention(days: 10)))
        #expect(report.failure == nil && report.droppedRuns.isEmpty)
        #expect(try archived(backup, "Deleted") == ["sub/B file B"])
        #expect(try await backup.state(of: 4) == days[4])
        #expect(try await backup.catalog().search("C").isEmpty)
        try await requireSettled(backup)
    }

    // MARK: Incremental

    @Test func incrementalPresetsKeepDeletedFilesUntilTheUserRemovesThem() async throws {
        let (backup, days) = try await fourDays(.incremental)
        try backup.age(byDays: 1_000)
        #expect(try await backup.cleanup().plan(.retention(Retention(days: 1))).isEmpty)
        #expect(try Set(backup.current().keys) == ["A", "K", "C", "sub", "sub/B"])

        let plan = try await backup.cleanup().plan(.deletedFiles)
        #expect(plan.versions.map(\.path.description) == ["C", "sub", "sub/B"])
        #expect(await try backup.cleanup().run(plan).failure == nil)
        #expect(try backup.current() == days[4])
        try await requireSettled(backup)
        try backup.write("back", to: "sub/B")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == backup.contents(of: backup.source))
        try await backup.requireConsistency()
    }

    @Test func aDeletionTheLastCompleteStateDoesNotKnowIsKept() async throws {
        let backup = try BackupFixture(.incremental)
        try backup.write("K", to: "K")
        try backup.write("C", to: "C")
        #expect(await backup.run().status == .complete)
        try backup.remove("C")
        try backup.write("K 2", to: "K")
        chmod(backup.source.appending(path: "K").path, 0)
        #expect(await backup.run().status == .omissions)
        #expect(try await backup.cleanup().plan(.deletedFiles).isEmpty)
        chmod(backup.source.appending(path: "K").path, 0o644)
    }

    // MARK: Excluded files

    @Test func excludedFilesGoWithAllVersions() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("1", to: "node_modules/x")
        try backup.write("keep", to: "node_modules/keep/y")
        try backup.write("A", to: "A")
        #expect(await backup.run().status == .complete)
        try backup.write("1 2", to: "node_modules/x")
        #expect(await backup.run().status == .complete)
        #expect(try await backup.cleanup().plan(.excludedFiles(backup.saved.matcher(profiles: []))).isEmpty)

        backup.saved.rules = [Rule(kind: .folderName("node_modules"))]
        backup.saved.exceptions = [path("S/node_modules/keep")]
        #expect(await backup.run().status == .complete)
        // A changed rule deletes nothing by itself.
        #expect(try backup.current()["node_modules/x"] == "file 1 2")
        let action = CleanupAction.excludedFiles(backup.saved.matcher(profiles: []))
        let plan = try await backup.cleanup().plan(action)
        #expect(plan.versions.map(\.path.description) == ["node_modules/x", "node_modules/x"])
        #expect(plan.total.files == 2 && plan.total.bytes == 4)
        let report = await try backup.cleanup().run(plan)
        #expect(report.failure == nil && report.removed.files == 2)
        #expect(try backup.current() == ["A": "file A", "node_modules": "folder", "node_modules/keep": "folder", "node_modules/keep/y": "file keep"])
        // Earlier states list the path as removed.
        #expect(try await backup.state(of: 1)["node_modules/x"] == "lost")
        #expect(try await backup.catalog().search("x").isEmpty)
        try await backup.requireConsistency()

        let next = await backup.run()
        #expect(next.status == .complete && next.outOfScope.isEmpty && next.copied.count == 0)
        // Without the rule, it is a new file.
        backup.saved.rules = []
        #expect(await backup.run().copied.files == 1)
        try await backup.requireConsistency()
    }

    // MARK: Trouble

    private static let points = [
        "removalPlanned:1", "uploadingCatalog:1", "catalogUploaded:1", "catalogSwitched:1", "removed:1", "removed:3", "removalDone:1",
    ]

    @Test(arguments: points) func aCrashNeverLeavesAnOfferForAFileThatIsGone(point: String) async throws {
        let (backup, days) = try await fourDays()
        try await backup.runUntilKilled(at: point, "cleanup", "--days", "10", "--confirm")
        try await backup.requireNothingOfferedIsGone()
        // The same on another Mac.
        let kept = backup.root.appending(path: "kept")
        try FileManager.default.copyItem(at: backup.catalogs, to: kept)
        try backup.loseCatalog()
        try await backup.importCatalog()
        try await backup.requireNothingOfferedIsGone("imported")
        try FileManager.default.removeItem(at: backup.catalogs)
        try FileManager.default.moveItem(at: kept, to: backup.catalogs)

        let report = try await backup.cleanUp(.retention(Retention(days: 10)))
        #expect(report.failure == nil && report.leftOver == 0)
        #expect(try await backup.catalog().offeredRuns().map(\.id) == [4, 3])
        for run in [3, 4] as [Int64] { #expect(try await backup.state(of: run) == days[run]) }
        #expect(try archived(backup, "Versions") == ["A file A  3"])
        try await requireSettled(backup)
    }

    @Test func aRunAfterACrashKeepsWhatHasTakenThePlace() async throws {
        let backup = try BackupFixture(.incremental)
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        try backup.write("A", to: "A", modified: time)
        try backup.write("C", to: "C", modified: time)
        #expect(await backup.run().status == .complete)
        try backup.remove("C")
        #expect(await backup.run().status == .complete)
        try await backup.runUntilKilled(at: "removalPlanned:1", "cleanup", "--deleted", "--confirm")
        // The same file is back before the cleanup has deleted its copy.
        try backup.write("C", to: "C", modified: time)
        #expect(await backup.run().status == .complete)
        let report = try await backup.cleanUp(.deletedFiles)
        #expect(report.failure == nil && report.leftOver == 0)
        #expect(try backup.current() == ["A": "file A", "C": "file C"])
        try await requireSettled(backup)
    }

    @Test func nothingIsDeletedIfTheCatalogCannotBeExported() async throws {
        let (backup, _) = try await fourDays()
        let before = try archived(backup, "Versions")
        let report = try await backup.cleanUp(Self.month) { if case .uploadingCatalog = $0 { throw DestinationError.full } }
        #expect(report.failure as? DestinationError == .full)
        #expect(report.leftOver == 1)
        #expect(try archived(backup, "Versions") == before)
        // The rest goes even if the cleanup itself has nothing to do.
        #expect(try await backup.cleanUp(.retention(Retention())).removed.files == 1)
        try await requireSettled(backup)
    }

    @Test func aFileSomeoneChangedStays() async throws {
        let (backup, _) = try await fourDays()
        let plan = try await backup.cleanup().plan(Self.month)
        let runs = try await backup.catalog().runsByFolder()
        let folder = try #require(runs.first { $0.value.id == 2 }?.key)
        let file = backup.set.appending(path: "Versions/\(folder)/S/A")
        try Data("someone's own".utf8).write(to: file)
        let report = await try backup.cleanup().run(plan)
        #expect(report.leftAlone.map(\.path.description) == ["A"])
        #expect(report.removed.files == 0 && report.leftOver == 0 && report.failure == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "someone's own")
    }

    @Test func aLinkInThePathLeadsNowhere() async throws {
        let (backup, _) = try await fourDays()
        let plan = try await backup.cleanup().plan(Self.month)
        let folder = try #require(try await backup.catalog().runsByFolder().first { $0.value.id == 2 }?.key)
        let place = backup.set.appending(path: "Versions/\(folder)/S"), outside = backup.root.appending(path: "outside")
        try FileManager.default.moveItem(at: place, to: outside)
        try FileManager.default.createSymbolicLink(at: place, withDestinationURL: outside)
        let report = await try backup.cleanup().run(plan)
        #expect(report.leftAlone.count == 1)
        #expect(try backup.contents(of: outside) == ["A": "file A1"])
    }

    @Test func aCleanupNeedsTheSetForItself() async throws {
        let (backup, _) = try await fourDays()
        let service = try backup.cleanup(), plan = try await service.plan(Self.month), before = try archived(backup, "Versions")
        func refused(_ expected: RunFailure) async throws {
            let report = try await backup.cleanUp(Self.month)
            #expect(report.failure as? RunFailure == expected)
            #expect(try archived(backup, "Versions") == before)
            #expect(try await backup.catalog().offeredRuns().count == 4)
        }
        let run = try backup.location().lockForWriting()
        try await refused(.alreadyRunning)
        run.release()
        // A restore reads copies that would go.
        let restore = try backup.location().lockForReading()
        try await refused(.alreadyRunning)
        restore.release()

        // Another Mac has the set.
        let other = Writer(macID: "other", macName: "Other")
        let store = try backup.location().openStore()
        try store.claim(as: other)
        let report = await service.run(plan)
        guard case .heldByAnotherMac = report.failure as? DestinationError else { Issue.record("\(report)"); return }
        #expect(try archived(backup, "Versions") == before)
        try store.releaseClaim()

        // An interrupted run comes first.
        try backup.write("new", to: "new")
        try await backup.runUntilKilled(at: "published:1")
        #expect(try await backup.cleanUp(Self.month).failure as? CatalogError == .runStillOpen(5))
        #expect(await backup.run().status == .complete)
        #expect(try await backup.cleanUp(Self.month).removed.files == 1)
        try await requireSettled(backup)
    }

    @Test func anOldCatalogDeletesNothing() async throws {
        let (backup, _) = try await fourDays()
        let old = backup.root.appending(path: "old")
        try FileManager.default.copyItem(at: backup.catalogs, to: old)
        #expect(await backup.run().status == .complete)
        try FileManager.default.removeItem(at: backup.catalogs)
        try FileManager.default.moveItem(at: old, to: backup.catalogs)
        #expect(try await backup.cleanUp(Self.month).failure as? RunFailure == .outdatedCatalog)
        #expect(try archived(backup, "Versions").count == 3)
    }

    @Test func aCanceledCleanupIsFinishedLater() async throws {
        let (backup, _) = try await fourDays()
        let service = try backup.cleanup { if case .removed = $0 { throw CancellationError() } }
        let plan = try await service.plan(.retention(Retention(days: 10)))
        #expect(plan.versions.count == 3)
        #expect(await service.run(plan).leftOver == 3)
        try await backup.requireNothingOfferedIsGone()
        #expect(try await backup.cleanUp(Self.month).removed.files == 3)
        try await requireSettled(backup)
    }
}
