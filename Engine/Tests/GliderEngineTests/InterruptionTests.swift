import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// Kills the real command line tool in the middle of a run and checks what the next run makes of it.
@Suite(.timeLimit(.minutes(3))) struct InterruptionTests {
    /// Every kind of change at once.
    private func change(_ backup: BackupFixture) throws {
        try backup.write("changed, new", to: "changed")
        try backup.write("changed too, new", to: "sub/changed")
        for name in ["deleted", "gone", "becomes folder", "becomes file", "Case.txt", "link", "Note.rtfd/gone"] { try backup.remove(name) }
        try backup.write("inside", to: "becomes folder/a/file")
        try backup.write("now a file", to: "becomes file")
        try backup.write("other case, new", to: "CASE.txt")
        symlink("sub/changed", backup.source.appending(path: "link").path)
        try backup.write("page 1, new", to: "Note.rtfd/1")
        try backup.write("page 3", to: "Note.rtfd/3")
        for index in 0..<5 { try backup.write("new \(index)", to: "new/\(index)") }
    }

    private func start(_ strategy: Strategy) async throws -> (backup: BackupFixture, before: [String: String], after: [String: String]) {
        let backup = try BackupFixture(strategy)
        for name in ["same", "changed", "sub/changed", "deleted", "gone/a", "gone/b/c", "becomes folder", "Case.txt"] {
            try backup.write("\(name), old", to: name)
        }
        for name in ["becomes file/x", "becomes file/y/z", "Note.rtfd/1", "Note.rtfd/2", "Note.rtfd/gone"] {
            try backup.write("\(name), old", to: name)
        }
        symlink("same", backup.source.appending(path: "link").path)
        #expect(await backup.run().status == .complete)
        try await backup.requireConsistency()
        let before = try backup.contents(of: backup.source)
        try change(backup)
        return (backup, before, try backup.contents(of: backup.source))
    }

    /// Whatever happened, each path holds one complete version.
    private func requireWholeFiles(_ backup: BackupFixture, _ before: [String: String], _ after: [String: String], _ point: String) throws {
        for (name, value) in try backup.current() where value != "folder" {
            #expect(value == before[name] || value == after[name], "\(name) after \(point)")
        }
    }

    private func finish(
        _ backup: BackupFixture, _ strategy: Strategy, _ before: [String: String], _ after: [String: String], _ point: String
    ) async throws {
        let report = await backup.run()
        #expect(report.status == .complete, "\(point): \(String(describing: report.failure)) \(report.omissions)")
        try await backup.requireConsistency("\(strategy), \(point)")
        let current = try backup.current()
        if strategy == .incremental {
            for (name, value) in after { #expect(current[name] == value, "\(name) after \(point)") }
            for name in ["deleted", "gone/a", "gone/b/c"] { #expect(current[name] == before[name], "\(name) after \(point)") }
        } else {
            #expect(current == after, "\(point)")
            let deleted = try backup.archived("Deleted")
            for name in ["deleted", "gone/a", "gone/b/c", "becomes file/x"] { #expect(deleted[name] == before[name], "\(name) after \(point)") }
        }
        if strategy == .versioned { #expect(try await backup.state(of: 1) == before, "\(point)") }
        #expect(try await backup.state(of: #require(report.run)) == after, "\(point)")
        #expect(await backup.run().copied.count == 0)
    }

    private static let points = [
        "reading:1", "staged:3", "journaled:1", "journaled:2", "cleared:1", "cleared:2", "published:1", "published:3",
        "published:8", "moved:1", "moved:2", "settled:1", "recorded:1", "recorded:2", "finished:1",
    ]

    @Test(arguments: Strategy.allCases, points) func aKilledRunIsFinishedByTheNextOne(_ strategy: Strategy, _ point: String) async throws {
        let (backup, before, after) = try await start(strategy)
        try await backup.runUntilKilled(at: point)
        try requireWholeFiles(backup, before, after, point)
        try await finish(backup, strategy, before, after, point)
    }

    @Test(arguments: ["archived:1", "archived:3"]) func aVersionThatWasMovedAwayGetsItsSuccessor(_ point: String) async throws {
        let (backup, before, after) = try await start(.versioned)
        try await backup.runUntilKilled(at: point)
        try await finish(backup, .versioned, before, after, point)
    }

    @Test(arguments: [
        ("published:3", "recovering:2"), ("published:3", "recovered:1"), ("archived:2", "published:1"), ("cleared:2", "cleared:1"),
        ("moved:2", "recovering:4"), ("journaled:2", "published:2"),
    ]) func theRecoveryCanBeInterruptedToo(_ first: String, _ second: String) async throws {
        let (backup, before, after) = try await start(.versioned)
        try await backup.runUntilKilled(at: first)
        try await backup.runUntilKilled(at: second)
        try await finish(backup, .versioned, before, after, "\(first), \(second)")
    }

    @Test(arguments: ["reading:2", "journaled:1", "published:2", "moved:1", "recorded:1", "finished:1"])
    func aKilledFirstRunIsContinued(_ point: String) async throws {
        let backup = try BackupFixture(.mirror)
        for index in 0..<9 { try backup.write("contents \(index)", to: "folder \(index % 2)/\(index)") }
        try await backup.runUntilKilled(at: point)
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(try backup.current() == backup.contents(of: backup.source))
        try await backup.requireConsistency("\(point)")
    }

    // MARK: Journal

    private func journal(_ backup: BackupFixture) throws -> URL {
        let folder = backup.set.appending(path: ".glider/journal")
        return try folder.appending(path: #require(FileManager.default.contentsOfDirectory(atPath: folder.path).first))
    }

    @Test(arguments: [1, 40, 2_000]) func aHalfWrittenLineWasNeverBegun(_ missing: Int) async throws {
        let (backup, before, after) = try await start(.versioned)
        try await backup.runUntilKilled(at: "journaled:2")
        let file = try journal(backup)
        try Data(contentsOf: file).dropLast(missing).write(to: file)
        try await finish(backup, .versioned, before, after, "\(missing) bytes missing")
    }

    @Test func aDamagedJournalLocksTheSetUntilTheUserDecides() async throws {
        let (backup, before, after) = try await start(.versioned)
        try await backup.runUntilKilled(at: "journaled:2")
        let file = try journal(backup)
        var data = try Data(contentsOf: file)
        let line = try #require(data.firstIndex(of: UInt8(ascii: "\n")))
        data[line + 100] ^= 1
        try data.write(to: file)

        let locked = await backup.run()
        guard case .damaged? = locked.failure as? DestinationError else { Issue.record("\(locked)"); return }
        #expect(try backup.contents(of: backup.set)[".glider/writer.json"] != nil)
        let accepted = await backup.run(acceptingUnclear: true)
        // The lost line had already been recorded, so nothing is missing.
        #expect(accepted.status == .complete)
        try await finish(backup, .versioned, before, after, "damaged")
    }

    @Test func filesThatNobodyCanExplainLockTheSet() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("old", to: "file")
        try backup.write("old", to: "other")
        _ = await backup.run()
        try backup.write("new, longer", to: "file")
        try await backup.runUntilKilled(at: "published:1")
        // Neither the old nor the new copy.
        let copy = backup.set.appending(path: "Current/S/file")
        try Data("edited by someone".utf8).write(to: copy)

        try backup.write("more", to: "more")
        for _ in 0..<2 {
            let locked = await backup.run()
            #expect(locked.failure as? RunFailure == .unclearAfterInterruption([path("S/file")]))
            #expect(try backup.current()["more"] == nil)
        }
        let accepted = await backup.run(acceptingUnclear: true)
        #expect(accepted.omissions.map(\.item.fullPath) == [path("S/file")])
        #expect(try backup.current()["file"] == "file edited by someone")
        #expect(try backup.current()["more"] == "file more")

        // As soon as the stranger's file is out of the way, everything is as it should be.
        try FileManager.default.removeItem(at: copy)
        #expect(await backup.run().status == .complete)
        try await backup.requireConsistency()
    }

    @Test func movesThatAServerForgotAreRepeated() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("old", to: "file")
        _ = await backup.run()
        try backup.write("new, longer", to: "file")
        try await backup.runUntilKilled(at: "recorded:1")
        // As if the server had lost its power: the catalog has the result, the files are where they were.
        let run = try #require(try await backup.catalog().latestRun()).folderName
        let files = FileManager.default, copy = backup.set.appending(path: "Current/S/file")
        let worker = try #require(files.contentsOfDirectory(atPath: backup.set.appending(path: ".glider/staging/\(run)").path).first)
        try files.moveItem(at: copy, to: backup.set.appending(path: ".glider/staging/\(run)/\(worker)/1"))
        try files.moveItem(at: backup.set.appending(path: "Versions/\(run)/S/file"), to: copy)

        #expect(await backup.run(checksCompleted: true).status == .complete)
        #expect(try backup.current() == ["file": "file new, longer"])
        #expect(try await backup.state(of: 1) == ["file": "file old"])
        try await backup.requireConsistency()
    }

    @Test func aJournalOfAnUnknownRunMeansThatTheCatalogIsTooOld() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("1", to: "one")
        _ = await backup.run()
        try Data().write(to: backup.set.appending(path: ".glider/journal/2030-01-01_000000-ABCD.jsonl"))
        #expect(await backup.run().failure as? RunFailure == .outdatedCatalog)
    }

    // MARK: First run

    private struct NotSaved: Error {}

    @Test func aSetWhosePresetWasNotSavedIsUsedByTheNextRun() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("1", to: "one")
        let failed = await backup.coordinator(save: { _ in throw NotSaved() }).run()
        #expect(failed.failure is NotSaved)
        #expect(backup.saved.backupSetID == nil)
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == ["one": "file 1"])

        // A set with a history belongs to another preset.
        backup.saved.backupSetID = nil
        guard case .alreadyABackupSet? = await backup.run().failure as? DestinationError else { Issue.record(); return }
    }

    @Test func aSecondRunOfTheSameSetIsRefused() async throws {
        let backup = try BackupFixture(.mirror)
        _ = await backup.run()
        try backup.write("1", to: "one")
        let inside = Mutex<RunReport?>(nil)
        let report = await backup.run { point in
            guard case .staged = point else { return }
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                let report = await backup.run()
                inside.withLock { $0 = report }
                done.signal()
            }
            done.wait()
        }
        #expect(inside.withLock { $0 }?.failure as? RunFailure == .alreadyRunning)
        #expect(report.status == .complete)
    }
}
