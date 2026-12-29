import Foundation
import Synchronization
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(5))) struct IntegrityCheckTests {
    /// Two runs. Four copies: `A` in two versions, `sub/B` deleted, and a link.
    private func backup() async throws -> BackupFixture {
        let backup = try BackupFixture(.versioned)
        try backup.write("A1", to: "A")
        try backup.write("B", to: "sub/B")
        try FileManager.default.createSymbolicLink(atPath: backup.source.appending(path: "link").path, withDestinationPath: "/nowhere")
        #expect(await backup.run().status == .complete)
        try backup.write("A 2", to: "A")
        try backup.remove("sub")
        #expect(await backup.run().status == .complete)
        return backup
    }

    private func check(_ backup: BackupFixture) async throws -> IntegrityReport { await IntegrityCheck(try backup.location()).run() }

    private func file(_ backup: BackupFixture, _ area: String, _ path: String) async throws -> URL {
        let run = try #require(try await backup.catalog().runsByFolder().first { $0.value.id == 2 }?.key)
        return backup.set.appending(path: "\(area)/\(run)/S/\(path)")
    }

    /// Every item with its inode and the times of its contents and its status.
    private func snapshot(_ backup: BackupFixture) throws -> [String: [Int]] {
        try Dictionary(uniqueKeysWithValues: ([""] + FileManager.default.subpathsOfDirectory(atPath: backup.set.path)).map { name in
            var info = stat()
            lstat(backup.set.appending(path: name).path, &info)
            return (name, [
                Int(info.st_ino), Int(info.st_size), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec,
                info.st_ctimespec.tv_nsec,
            ])
        })
    }

    @Test func aSoundBackupIsIntactAndStaysAsItIs() async throws {
        let backup = try await backup(), before = try snapshot(backup)
        let report = try await check(backup)
        #expect(report.failure == nil && report.problems.isEmpty && report.uncertain.isEmpty && !report.wasCanceled)
        #expect(report.intact.files == 4 && report.intact.bytes == 6)
        #expect(try snapshot(backup) == before)
    }

    @Test func missingAndDamagedCopiesAreFoundInEveryArea() async throws {
        let backup = try await backup()
        // Same size and time, so only the contents tell.
        let current = backup.set.appending(path: "Current/S/A")
        let time = try FileManager.default.attributesOfItem(atPath: current.path)[.modificationDate]!
        try Data("A 3".utf8).write(to: current)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: current.path)
        try FileManager.default.removeItem(at: await file(backup, "Versions", "A"))
        chmod(try await file(backup, "Deleted", "sub/B").path, 0)
        let link = backup.set.appending(path: "Current/S/link")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: backup.source)

        let before = try snapshot(backup), report = try await check(backup)
        #expect(report.failure == nil && report.uncertain.isEmpty)
        #expect(report.intact.files == 0)
        let found = report.problems.map { "\($0.path) \($0.version.version.size) \($0.reason)" }
        #expect(found.sorted() == ["S/A 2 missing", "S/A 3 damaged", "S/link 8 damaged", "S/sub/B 1 unreadable(errno: 13)"])
        #expect(try snapshot(backup) == before)
        chmod(try await file(backup, "Deleted", "sub/B").path, 0o644)
    }

    @Test func aPausedCheckWaitsAndThenGoesOn() async throws {
        let backup = try await backup(), check = IntegrityCheck(try backup.location()), isDone = Mutex(false)
        check.pause()
        let run = Task {
            let report = await check.run()
            isDone.withLock { $0 = true }
            return report
        }
        for await progress in check.progress where progress.phase == .checking {
            #expect(progress.isPaused && progress.filesTotal == 4)
            break
        }
        // A cleanup has to wait as well.
        #expect(try await backup.cleanUp(.deletedFiles).failure as? RunFailure == .alreadyRunning)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!isDone.withLock { $0 })
        check.resume()
        let report = await run.value
        #expect(report.failure == nil && report.intact.files == 4)
    }

    @Test func aCheckCanBeStopped() async throws {
        let backup = try await backup(), check = IntegrityCheck(try backup.location())
        check.pause()
        let run = Task { await check.run() }
        var last = RunProgress()
        for await progress in check.progress {
            last = progress
            if progress.phase == .checking { run.cancel() }
        }
        let report = await run.value
        #expect(last.filesDone == 0 && last.bytesDone == 0 && last.filesTotal == 4)
        #expect(report.wasCanceled && report.failure == nil && report.problems.isEmpty)
        #expect(try await backup.cleanUp(.deletedFiles).failure == nil)
    }

    @Test func aBackupUnderWayIsNoDamage() async throws {
        let backup = try await backup()
        try backup.write("A  3", to: "A")
        try backup.write("D", to: "D")
        let atWork = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        let run = Task {
            // The files have moved, and the catalog does not know yet.
            await backup.run { point in
                if case .moved(1) = point {
                    atWork.signal()
                    goOn.wait()
                }
            }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                atWork.wait()
                continuation.resume()
            }
        }
        let sound = try await check(backup)
        #expect(sound.problems.isEmpty && sound.uncertain.isEmpty && sound.intact.files == 4)
        // Something that is really gone is not certain before the backup has ended.
        try FileManager.default.removeItem(at: await file(backup, "Versions", "A"))
        let early = try await check(backup)
        #expect(early.problems.isEmpty && early.uncertain.map(\.reason) == [.missing])
        goOn.signal()
        #expect(await run.value.status == .complete)
        let late = try await check(backup)
        #expect(late.problems.map(\.reason) == [.missing] && late.uncertain.isEmpty && late.intact.files == 5)
    }

    @Test func anOldCatalogIsNotUsed() async throws {
        let backup = try await backup(), old = backup.root.appending(path: "old")
        try FileManager.default.copyItem(at: backup.catalogs, to: old)
        #expect(await backup.run().status == .complete)
        try FileManager.default.removeItem(at: backup.catalogs)
        try FileManager.default.moveItem(at: old, to: backup.catalogs)
        #expect(try await check(backup).failure as? RunFailure == .outdatedCatalog)
    }

    @Test func aLostDestinationIsNoDamage() async throws {
        let backup = try await backup()
        try FileManager.default.moveItem(at: backup.set, to: backup.root.appending(path: "away"))
        let report = try await check(backup)
        #expect(report.failure as? DestinationError == .noBackupSet)
        #expect(report.problems.isEmpty && report.uncertain.isEmpty)
    }
}
