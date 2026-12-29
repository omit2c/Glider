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
