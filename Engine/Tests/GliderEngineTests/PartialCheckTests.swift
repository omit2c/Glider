import Foundation
import Testing
@testable import GliderEngine

/// Checks that read a part of the copies after each backup.
@Suite(.timeLimit(.minutes(5))) struct PartialCheckTests {
    private static let day: TimeInterval = 86_400
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func backup(files: Int) async throws -> BackupFixture {
        let backup = try BackupFixture(.versioned)
        for number in 0..<files { try backup.write("\(number)", to: "\(number)") }
        #expect(await backup.run().status == .complete)
        return backup
    }

    @discardableResult
    private func check(_ backup: BackupFixture, onDay day: Double, limit: Duration = .seconds(600)) async throws -> IntegrityReport {
        var part = IntegrityCheck.Part()
        part.limit = limit
        let report = await IntegrityCheck(try backup.location(), part: part, now: start + day * Self.day).run()
        #expect(report.failure == nil && !report.wasCanceled)
        return report
    }

    private func checkAll(_ backup: BackupFixture, onDay day: Double) async throws -> IntegrityReport {
        await IntegrityCheck(try backup.location(), now: start + day * Self.day).run()
    }

    private func health(_ backup: BackupFixture) async throws -> BackupHealth {
        try await BackupHealth(of: #require(backup.saved.backupSetID), catalogFolder: backup.catalogs, backup.catalog())
    }

    @Test func everythingIsReadOnceInAMonth() async throws {
        let backup = try await backup(files: 60)
        #expect(try await health(backup).roundStartedAt == nil)
        var counts: [Int] = []
        for day in 0..<30 { counts.append(try await check(backup, onDay: Double(day)).intact.files) }
        #expect(counts.reduce(0, +) == 60 && counts.max()! <= 4, "\(counts)")
        let first = try await health(backup)
        #expect(first.completedAt == start + 29 * Self.day && first.share == 0 && first.problems.isEmpty)
        // And once more.
        for day in 30..<45 { try await check(backup, onDay: Double(day)) }
        let second = try await health(backup)
        #expect(second.completedAt == first.completedAt && second.share > 0.4 && second.share < 0.6)
    }

    @Test func frequentBackupsReadLittleAndALongBreakIsMadeUpFor() async throws {
        let backup = try await backup(files: 60)
        #expect((1...2).contains(try await check(backup, onDay: 0).intact.files))
        #expect(try await check(backup, onDay: 0).intact.files == 0)
        var count = 0
        for hour in 1...24 { count += try await check(backup, onDay: Double(hour) / 24).intact.files }
        #expect((1...3).contains(count))
        #expect(try await check(backup, onDay: 15).intact.files > 20)
        try await check(backup, onDay: 100)
        #expect(try await health(backup).completedAt == start + 100 * Self.day)
    }

    @Test func aLargeFileIsReadOnlyOnce() async throws {
        let backup = try await backup(files: 1)
        var days: [Int] = []
        for day in 0..<40 where try await check(backup, onDay: Double(day)).intact.files == 1 { days.append(day) }
        #expect(days == [29])
    }

    @Test func aSlowServerEndsThePartEarly() async throws {
        let backup = try await backup(files: 60)
        let left = 60 - (try await check(backup, onDay: 0).intact.files)
        let report = try await check(backup, onDay: 100, limit: .zero)
        #expect(report.intact.files >= 1 && report.intact.files < left)
        #expect(try await health(backup).completedAt == nil)
        #expect(try await check(backup, onDay: 101).intact.files == left - report.intact.files)
        #expect(try await health(backup).completedAt == start + 101 * Self.day)
    }

    @Test func damageStaysKnownUntilItIsGone() async throws {
        let backup = try await backup(files: 2), copy = backup.set.appending(path: "Current/S/0")
        try Data("x".utf8).write(to: copy)
        try await check(backup, onDay: 100)
        try await check(backup, onDay: 200)
        var health = try await health(backup)
        #expect(health.problems.map(\.path) == [path("S/0")] && health.problems.map(\.reason) == [.damaged] && health.hasNews)

        // Nothing else is due, but the damaged copy is looked at again, and it stays seen.
        try BackupHealth.markSeen(of: #require(backup.saved.backupSetID), catalogFolder: backup.catalogs)
        #expect(try await check(backup, onDay: 200).problems.count == 1)
        health = try await self.health(backup)
        #expect(health.problems.count == 1 && !health.hasNews)

        try Data("0".utf8).write(to: copy)
        #expect(try await check(backup, onDay: 200).problems.isEmpty)
        #expect(try await self.health(backup).problems.isEmpty)
    }

    @Test func damageOfARemovedVersionIsForgotten() async throws {
        let backup = try await backup(files: 2)
        try backup.remove("0")
        #expect(await backup.run().status == .complete)
        let run = try #require(try await backup.catalog().runsByFolder().first { $0.value.id == 2 }?.key)
        try Data("xy".utf8).write(to: backup.set.appending(path: "Deleted/\(run)/S/0"))
        #expect(try await checkAll(backup, onDay: 0).problems.count == 1)
        #expect(try await health(backup).problems.count == 1)
        try await backup.catalog().relocate(backup.catalog().copies().filter { $0.path == path("0") }.map { ($0.id, .removed) })
        #expect(try await health(backup).problems.isEmpty)
        #expect(try await check(backup, onDay: 100).problems.isEmpty)
    }

    @Test func aFullCheckCountsForEverything() async throws {
        let backup = try await backup(files: 60)
        try await check(backup, onDay: 0)
        #expect(try await checkAll(backup, onDay: 5).intact.files == 60)
        let health = try await health(backup)
        #expect(health.completedAt == start + 5 * Self.day && health.share == 0)
        #expect(try await check(backup, onDay: 5).intact.files == 0)
        #expect((1...2).contains(try await check(backup, onDay: 6).intact.files))
    }

    @Test func aStoppedCheckLeavesTheRecordAlone() async throws {
        let backup = try await backup(files: 60)
        try await check(backup, onDay: 0)
        let before = try Data(contentsOf: backup.location().checkRecord)
        let check = IntegrityCheck(try backup.location(), part: .init(), now: start + 100 * Self.day)
        check.pause()
        let run = Task { await check.run() }
        for await progress in check.progress where progress.phase == .checking { run.cancel() }
        #expect(await run.value.wasCanceled)
        #expect(try Data(contentsOf: backup.location().checkRecord) == before)
    }
}

/// A backup makes damaged and missing copies again, as long as the original still has the same contents.
@Suite(.timeLimit(.minutes(5))) struct RepairTests {
    /// The size and the time stay, as if the drive had lost some bits.
    private func damage(_ name: String, in backup: BackupFixture) throws {
        let copy = backup.set.appending(path: "Current/S/\(name)")
        let time = try FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate]!
        try Data(String(repeating: "x", count: Data(contentsOf: copy).count).utf8).write(to: copy)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: copy.path)
    }

    @discardableResult
    private func check(_ backup: BackupFixture, part: IntegrityCheck.Part? = nil) async throws -> [IntegrityReport.Problem] {
        let report = await IntegrityCheck(try backup.location(), part: part).run()
        #expect(report.failure == nil)
        return report.problems
    }

    private func health(_ backup: BackupFixture) async throws -> BackupHealth {
        try await BackupHealth(of: #require(backup.saved.backupSetID), catalogFolder: backup.catalogs, backup.catalog())
    }

    private func backup(_ strategy: Strategy, _ files: [String]) async throws -> BackupFixture {
        let backup = try BackupFixture(strategy)
        for name in files { try backup.write("contents of \(name)", to: name) }
        #expect(await backup.run().status == .complete)
        return backup
    }

    @Test(arguments: Strategy.allCases) func damagedAndMissingCopiesAreMadeAgain(_ strategy: Strategy) async throws {
        let backup = try await backup(strategy, ["a", "folder/b", "c", "Doc.rtfd/part", "Doc.rtfd/other"])
        let whole = try backup.current()
        for name in ["a", "Doc.rtfd/part"] { try damage(name, in: backup) }
        try FileManager.default.removeItem(at: backup.set.appending(path: "Current/S/folder"))
        // Touched, so its contents have to be compared as well.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.source.appending(path: "a").path)
        #expect(try await check(backup).count == 3)
        let entries = try await backup.catalog().copies().map(\.id).sorted()

        let plan = try await backup.coordinator().preview()
        #expect(plan.summary.toRepair.files == 3 && plan.summary.changed.count == 0 && plan.summary.toVerify.files == 0)
        let report = await backup.run()
        #expect(report.status == .complete && report.copied.files == 3 && report.replaced.files == 0)
        #expect(Set(report.repairedCopies.map(\.fullPath)) == [path("S/a"), path("S/Doc.rtfd/part")])
        #expect(report.missingCopies.map(\.fullPath) == [path("S/folder/b")])
        #expect(try backup.current() == whole)
        // Still the same versions, and nothing damaged was kept.
        #expect(try await backup.catalog().copies().map(\.id).sorted() == entries)
        #expect(try await backup.state(of: 1) == backup.state(of: 2))
        #expect(try backup.archived("Versions").isEmpty && backup.archived("Deleted").isEmpty)

        #expect(try await health(backup).problems.isEmpty)
        #expect(await backup.run().copied.files == 0)
        #expect(try await check(backup).isEmpty)
    }

    /// The scan cannot tell this from an unchanged file, but the backup must not mix up the two versions.
    @Test func otherContentsMakeANewVersion() async throws {
        let backup = try await backup(.versioned, ["a"]), file = backup.source.appending(path: "a")
        let time = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        try FileManager.default.removeItem(at: backup.set.appending(path: "Current/S/a"))
        #expect(try await check(backup).count == 1)
        try backup.write("CONTENTS OF A", to: "a", modified: time)
        let report = await backup.run()
        #expect(report.status == .complete && report.replaced.files == 1 && report.repairedCopies.isEmpty)
        #expect(try backup.current() == ["a": "file CONTENTS OF A"])
        #expect(try await backup.catalog().newestVersion(of: path("a"), source: 1)?.firstRun == 2)
    }

    @Test func aCopyThatSomeoneHasChangedStays() async throws {
        let backup = try await backup(.mirror, ["a", "b"]), copy = backup.set.appending(path: "Current/S/a")
        try Data("edited".utf8).write(to: copy)
        #expect(try await check(backup).count == 1)
        #expect(await backup.run().status == .complete)
        #expect(try backup.current()["a"] == "file edited")
        var health = try await health(backup)
        #expect(health.problems.count == 1 && Array(health.obstacles.values) == [.changedOutside])
        #expect(try await backup.coordinator().preview().summary.toRepair.count == 0)
        // Once it is gone, there is nothing to lose.
        try FileManager.default.removeItem(at: copy)
        #expect(await backup.run().missingCopies.count == 1)
        health = try await self.health(backup)
        #expect(try health.problems.isEmpty && backup.current()["a"] == "file contents of a")
    }

    /// A broken drive must not have the same file copied to it again with each backup.
    @Test func aCopyThatIsDamagedAgainIsLeftToTheUser() async throws {
        let backup = try await backup(.versioned, ["a"]), id = try #require(backup.saved.backupSetID)
        try damage("a", in: backup)
        #expect(try await check(backup).count == 1)
        try BackupHealth.markSeen(of: id, catalogFolder: backup.catalogs)
        #expect(await backup.run().repairedCopies.count == 1)
        try damage("a", in: backup)
        #expect(try await check(backup, part: .init()).count == 1)
        let health = try await health(backup)
        #expect(Array(health.obstacles.values) == [.damagedAgain] && health.hasNews)
        #expect(await backup.run().repairedCopies.isEmpty)
        // Whoever starts a check wants to know, and gets another attempt.
        #expect(try await check(backup).count == 1)
        #expect(await backup.run().repairedCopies.count == 1)
        #expect(try await check(backup).isEmpty)
    }

    /// Everything can be gone, and that is no unusual amount of changes.
    @Test func manyMissingCopiesNeedNoConfirmation() async throws {
        let backup = try await backup(.versioned, (0..<30).map { "\($0)" })
        let whole = try backup.current()
        for name in whole.keys { try FileManager.default.removeItem(at: backup.set.appending(path: "Current/S/\(name)")) }
        #expect(try await check(backup).count == 30)
        let report = await backup.run()
        #expect(try report.status == .complete && report.held.isEmpty && backup.current() == whole)
    }

    @Test(arguments: ["staged", "journaled", "published", "settled", "recorded"])
    func aRepairSurvivesACrash(at point: String) async throws {
        let backup = try await backup(.versioned, ["a", "b"])
        let whole = try backup.current()
        try damage("a", in: backup)
        try FileManager.default.removeItem(at: backup.set.appending(path: "Current/S/b"))
        #expect(try await check(backup).count == 2)
        try await backup.runUntilKilled(at: "\(point):1")
        #expect(await backup.run(checksCompleted: true).status == .complete)
        #expect(try backup.current() == whole)
        #expect(try await backup.catalog().copies().count == 2)
        #expect(try await check(backup).isEmpty)
    }

    @Test(arguments: CloudMode.allCases) func aFileInICloudIsFetchedForItsCopyIfThatIsAllowed(_ mode: CloudMode) async throws {
        let backup = try await backup(.versioned, ["a"])
        try damage("a", in: backup)
        #expect(try await check(backup).count == 1)
        backup.saved.cloudMode = mode
        try backup.cloud.offload(backup.source.appending(path: "a"))
        let report = await backup.run()
        #expect(report.status == .complete && report.omissions.isEmpty)
        #expect(report.repairedCopies.count == (mode == .localOnly ? 0 : 1))
        #expect(try await health(backup).problems.count == (mode == .localOnly ? 1 : 0))
        #expect(try await check(backup).count == (mode == .localOnly ? 1 : 0))
    }
}
