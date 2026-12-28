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

    /// A folder leaves no trace, so only the step itself says that it was there.
    @Test(arguments: Strategy.allCases, ["published:1", "journaled:1", "moved:1"])
    func anEmptyFolderThatBecomesAFile(_ strategy: Strategy, _ point: String) async throws {
        let backup = try BackupFixture(strategy)
        try backup.write("k", to: "keep")
        try FileManager.default.createDirectory(at: backup.source.appending(path: "x/y"), withIntermediateDirectories: true)
        _ = await backup.run()
        try backup.remove("x")
        try backup.write("now a file", to: "x")
        try await backup.runUntilKilled(at: point)
        let report = await backup.run()
        #expect(report.status == .complete, "\(String(describing: report.failure))")
        #expect(try backup.current() == ["keep": "file k", "x": "file now a file"])
        try await backup.requireConsistency()
    }

    /// The copy that had to make room was gone already, and the new one has nearly the same name.
    @Test func aMissingCopyDoesNotBlockItsSuccessor() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["keep", "Case.txt"] { try backup.write("old", to: name) }
        _ = await backup.run()
        try FileManager.default.removeItem(at: backup.set.appending(path: "Current/S/Case.txt"))
        try backup.remove("Case.txt")
        try backup.write("new, longer", to: "CASE.txt")
        try await backup.runUntilKilled(at: "published:1")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == ["keep": "file old", "CASE.txt": "file new, longer"])
        try await backup.requireConsistency()
    }

    // MARK: Servers

    @Test func aStepThatHadFailedIsNotConfirmed() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("k", to: "keep")
        _ = await backup.run()
        let stranger = backup.set.appending(path: "Current/S/new")
        try Data("stranger".utf8).write(to: stranger)
        try backup.write("mine", to: "new")
        try await backup.runUntilKilled(at: "recorded:1")
        let report = await backup.run(checksCompleted: true)
        #expect(report.status == .omissions)
        #expect(report.omissions.map(\.item.fullPath) == [path("S/new")])
        #expect(try backup.current()["new"] == "file stranger")
        try FileManager.default.removeItem(at: stranger)
        #expect(await backup.run(checksCompleted: true).status == .complete)
        try await backup.requireConsistency()
    }

    /// Repeating the step now would succeed, but the catalog has recorded that it did not.
    @Test func aStepWhoseObstacleIsGoneIsNotRepeatedBehindTheCatalog() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("old", to: "file")
        _ = await backup.run()
        try backup.write("new, longer", to: "file")
        let copy = backup.set.appending(path: "Current/S/file").path
        #expect(chflags(copy, UInt32(UF_IMMUTABLE)) == 0)
        try await backup.runUntilKilled(at: "recorded:1")
        #expect(chflags(copy, 0) == 0)
        #expect(await backup.run(checksCompleted: true).status == .complete)
        #expect(try backup.current() == ["file": "file new, longer"])
        #expect(try await backup.state(of: 1) == ["file": "file old"])
        try await backup.requireConsistency()
    }

    /// Whether the server comes back during the run or not, nobody may forget that a file is missing.
    @Test(arguments: [0, 1]) func aFileThatAServerLostIsNotForgotten(_ reconnects: Int) async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("a", to: "a")
        let isDone = Mutex(false)
        let report = await backup.coordinator(
            checksCompleted: true, reconnects: Array(repeating: .milliseconds(10), count: reconnects),
            hook: { point in
                guard case .recorded = point, !isDone.withLock({ let old = $0; $0 = true; return old }) else { return }
                try FileManager.default.removeItem(at: backup.set.appending(path: "Current/S/a"))
                throw DestinationError.connectionLost
            }
        ).run()
        #expect(report.status == .failed)
        for _ in 0..<2 {
            let locked = await backup.run(checksCompleted: true)
            #expect(locked.failure as? RunFailure == .unclearAfterInterruption([path("S/a")]))
        }
        #expect(await backup.run(acceptingUnclear: true, checksCompleted: true).status == .complete)
        #expect(try backup.current() == ["a": "file a"])
        try await backup.requireConsistency()
    }

    // MARK: Calls that hang

    /// One step hangs after it has archived the old version, and another one loses the connection.
    private func hang(_ backup: BackupFixture, _ go: DispatchSemaphore) throws -> @Sendable (RunPoint) throws -> Void {
        for name in ["a", "b"] { try backup.write("new, \(name)", to: name) }
        let isHanging = Mutex(false), isFirst = Mutex(true)
        return { point in
            switch point {
            case .archived(path("S/a")) where isFirst.withLock({ $0 }):
                isHanging.withLock { $0 = true }
                go.wait()
            case .archived(path("S/b")) where isFirst.withLock({ $0 }):
                while !isHanging.withLock({ $0 }) { usleep(1_000) }
                isFirst.withLock { $0 = false }
                throw DestinationError.connectionLost
            default: break
            }
        }
    }

    @Test func theRecoveryWaitsForMovesThatStillHang() async throws {
        let backup = try BackupFixture(.versioned)
        for name in ["a", "b"] { try backup.write("old", to: name) }
        _ = await backup.run()
        let go = DispatchSemaphore(value: 0), isFree = Mutex(false)
        let hook = try hang(backup, go)
        Task.detached {
            try? await Task.sleep(for: .seconds(7))
            isFree.withLock { $0 = true }
            go.signal()
        }
        let report = await backup.coordinator(reconnects: Array(repeating: .milliseconds(100), count: 600), hook: { point in
            if case .recovering = point { #expect(isFree.withLock { $0 }) }
            try hook(point)
        }).run()
        #expect(report.status == .complete, "\(String(describing: report.failure))")
        #expect(try backup.current() == ["a": "file new, a", "b": "file new, b"])
        #expect(try await backup.state(of: 1) == ["a": "file old", "b": "file old"])
        try await backup.requireConsistency()
    }

    @Test func theNextRunWaitsForMovesThatStillHang() async throws {
        let backup = try BackupFixture(.versioned)
        for name in ["a", "b"] { try backup.write("old", to: name) }
        _ = await backup.run()
        let go = DispatchSemaphore(value: 0)
        #expect(await backup.run(hook: try hang(backup, go)).status == .failed)
        #expect(await backup.run().failure as? RunFailure == .alreadyRunning)
        go.signal()
        var report = await backup.run()
        for _ in 0..<200 where report.failure as? RunFailure == .alreadyRunning {
            try await Task.sleep(for: .milliseconds(20))
            report = await backup.run()
        }
        #expect(report.status == .complete, "\(String(describing: report.failure))")
        #expect(try backup.current() == ["a": "file new, a", "b": "file new, b"])
        #expect(try await backup.state(of: 1) == ["a": "file old", "b": "file old"])
        try await backup.requireConsistency()
    }

    @Test func aSourceFileThatHangsIsLeftOut() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["fine", "hangs"] { try backup.write("text", to: name) }
        let go = DispatchSemaphore(value: 0)
        defer { go.signal() }
        let report = await backup.run(stallLimit: .seconds(8)) { if case .reading(path("S/hangs")) = $0 { go.wait() } }
        #expect(report.status == .omissions, "\(String(describing: report.failure))")
        #expect(report.omissions.map(\.reason) == [.unreadable(errno: ETIMEDOUT)])
        #expect(try backup.current() == ["fine": "file text"])
    }

    /// Reading a large file back takes longer than a single call may, so every block has to show a sign of life.
    @Test func aLongRecoveryIsNotTakenForAHungOne() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write(String(repeating: "0123456789abcdef", count: 1 << 19), to: "big")   // 8 MB
        try await backup.runUntilKilled(at: "journaled:1")
        let store = try DestinationStore.open(
            at: DestinationAddress(
                folder: URL(filePath: backup.saved.destination.lastKnownPath), subfolder: path(#require(backup.saved.destinationSubfolder)),
                volume: #require(backup.saved.destinationVolume)),
            expecting: #require(backup.saved.backupSetID), avoiding: [])
        try store.claim(as: Writer(macID: "mac", macName: "Mac"))
        let run = try #require(try await backup.catalog().latestRun())
        let step = try #require(try Journal.batches(of: run, in: store).last?.steps.last)
        var signs = 0
        let outcome = try StepRunner(store: store, run: run, lock: nil, hook: { _ in })
            .recover(step, acceptingUnclear: false, checkpoint: { signs += 1 })
        #expect(outcome?.changes.count == 1)
        #expect(signs >= 8)
        #expect(try backup.current().keys.sorted() == ["big"])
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
