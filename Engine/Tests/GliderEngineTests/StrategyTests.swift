import Foundation
import Synchronization
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(1))) struct StrategyTests {
    @Test(arguments: Strategy.allCases) func aChangedFile(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        try backup.write("one", to: "a/file")
        #expect(await backup.run().status == .complete)
        try backup.write("two!", to: "a/file")
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(report.copied == ChangePlan.Total(files: 1, folders: 0, bytes: 4))
        #expect(report.replaced == report.copied)
        #expect(try backup.current() == ["a": "folder", "a/file": "file two!"])
        #expect(try backup.archived("Versions") == (strategy == .versioned ? ["a/file": "file one"] : [:]))
        #expect(try backup.archived("Deleted").isEmpty)
        try await backup.requireConsistency()
    }

    @Test(arguments: Strategy.allCases) func aDeletedFolder(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        for name in ["gone/a", "gone/deep/b", "kept"] { try backup.write(name, to: name) }
        _ = await backup.run()
        let all = try backup.current()
        try backup.remove("gone")
        // Finder leaves this in every folder someone looks at.
        try Data().write(to: backup.set.appending(path: "Current/S/gone/deep/.DS_Store"))
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(report.deleted.files == 2 && report.deleted.folders == 2)
        #expect(try await backup.state(of: #require(report.run)) == ["kept": "file kept"])
        try? FileManager.default.removeItem(at: backup.set.appending(path: "Current/S/gone/deep/.DS_Store"))
        #expect(try backup.current() == (strategy == .incremental ? all : ["kept": "file kept"]))
        #expect(try backup.archived("Deleted") == (strategy == .incremental ? [:] : ["gone/a": "file gone/a", "gone/deep/b": "file gone/deep/b"]))
        try await backup.requireConsistency()
        let next = await backup.run()
        #expect(next.status == .complete && next.deleted.count == 0)
    }

    @Test(arguments: Strategy.allCases) func aFileThatComesBack(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        try backup.write("first", to: "folder/file")
        try backup.write("x", to: "x")   // an empty source would delete nothing
        _ = await backup.run()
        try backup.remove("folder")
        _ = await backup.run()
        try backup.write("second", to: "folder/file")
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(try backup.current() == ["folder": "folder", "folder/file": "file second", "x": "file x"])
        #expect(try backup.archived("Deleted") == (strategy == .incremental ? [:] : ["folder/file": "file first"]))
        try await backup.requireConsistency()
        if strategy != .incremental {
            #expect(try await backup.state(of: 1)["folder/file"] == "file first")
            #expect(try await backup.state(of: 2) == ["x": "file x"])
        }
    }

    @Test(arguments: Strategy.allCases) func aFileThatBecomesAFolderAndBack(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        try backup.write("a file", to: "x")
        _ = await backup.run()
        try backup.remove("x")
        try backup.write("inside", to: "x/y/z")
        let second = await backup.run()
        #expect(second.status == .complete)
        #expect(try backup.current() == ["x": "folder", "x/y": "folder", "x/y/z": "file inside"])
        try await backup.requireConsistency()

        try backup.remove("x")
        try backup.write("a file again", to: "x")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == ["x": "file a file again"])
        // Even an incremental preset cannot keep both at one path. It keeps the old copies elsewhere.
        #expect(try backup.archived("Deleted")["x/y/z"] == "file inside")
        #expect(try backup.archived(strategy == .versioned ? "Versions" : "Deleted")["x"] == "file a file")
        try await backup.requireConsistency()
        if strategy == .versioned {
            #expect(try await backup.state(of: 1) == ["x": "file a file"])
            #expect(try await backup.state(of: 2) == ["x": "folder", "x/y": "folder", "x/y/z": "file inside"])
        }
    }

    @Test(arguments: Strategy.allCases) func aNameThatChangesItsLetterCase(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        try backup.write("1", to: "Folder/Read me")
        try backup.write("2", to: "Note.rtfd/page")
        _ = await backup.run()
        for (old, new) in [("Folder", "FOLDER"), ("Note.rtfd", "NOTE.rtfd")] {
            let url = backup.source
            try FileManager.default.moveItem(at: url.appending(path: old), to: url.appending(path: "temporary"))
            try FileManager.default.moveItem(at: url.appending(path: "temporary"), to: url.appending(path: new))
        }
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == [
            "FOLDER": "folder", "FOLDER/Read me": "file 1", "NOTE.rtfd": "folder", "NOTE.rtfd/page": "file 2",
        ])
        try await backup.requireConsistency()
        #expect(await backup.run().copied.count == 0)
    }

    /// The package leaves together with the folder and is new afterwards.
    @Test(arguments: Strategy.allCases) func aFolderWithAPackageThatChangesItsLetterCase(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        for name in ["keep", "Docs/Note.rtfd/page", "Docs/plain"] { try backup.write(name, to: name) }
        _ = await backup.run()
        try backup.rename("Docs", to: "DOCS")
        let report = await backup.run()
        #expect(report.status == .complete, "\(String(describing: report.failure)) \(report.omissions)")
        #expect(try backup.current() == backup.contents(of: backup.source))
        #expect(try backup.archived("Deleted")["Docs/Note.rtfd/page"] == "file Docs/Note.rtfd/page")
        #expect(try await backup.state(of: 1)["Docs/Note.rtfd/page"] == "file Docs/Note.rtfd/page")
        try await backup.requireConsistency()
        #expect(await backup.run().copied.count == 0)
    }

    @Test(arguments: Strategy.allCases) func aPackageThatIsDeleted(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        try backup.write("1", to: "docs/Note.rtfd/page")
        try backup.write("2", to: "docs/other")
        _ = await backup.run()
        try backup.remove("docs/Note.rtfd")
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(report.deleted.files == 1 && report.deleted.folders == 1)
        #expect(try backup.current()["docs/Note.rtfd/page"] == (strategy == .incremental ? "file 1" : nil))
        try await backup.requireConsistency()
    }

    @Test func aFileThatBecomesAPackage() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("plain", to: "Note.rtfd")
        _ = await backup.run()
        try backup.remove("Note.rtfd")
        try backup.write("page", to: "Note.rtfd/page")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == ["Note.rtfd": "folder", "Note.rtfd/page": "file page"])
        #expect(try backup.archived("Versions") == ["Note.rtfd": "file plain"])
        // An empty package is no accident.
        try backup.remove("Note.rtfd/page")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == ["Note.rtfd": "folder"])
        try await backup.requireConsistency()
    }

    /// The example of the design.
    @Test func timeTravelShowsEveryDay() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("A1", to: "A")
        try backup.write("B", to: "B")
        let monday = try #require(await backup.run().run)
        try backup.write("A 2", to: "A")
        try backup.write("C", to: "C")
        let tuesday = try #require(await backup.run().run)
        try backup.remove("B")
        let wednesday = try #require(await backup.run().run)
        #expect(try await backup.state(of: monday) == ["A": "file A1", "B": "file B"])
        #expect(try await backup.state(of: tuesday) == ["A": "file A 2", "B": "file B", "C": "file C"])
        #expect(try await backup.state(of: wednesday) == ["A": "file A 2", "C": "file C"])
    }

    @Test func newTagsAloneMakeANewVersion() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("text", to: "file")
        let file = backup.source.appending(path: "file").path
        #expect(setxattr(file, "org.glider.tag", "red", 3, 0, 0) == 0)
        _ = await backup.run()
        #expect(setxattr(file, "org.glider.tag", "blue", 4, 0, 0) == 0)
        let report = await backup.run()
        #expect(report.replaced.files == 1)
        var value = [UInt8](repeating: 0, count: 10)
        #expect(getxattr(backup.set.appending(path: "Current/S/file").path, "org.glider.tag", &value, 10, 0, 0) == 4)
        #expect(await backup.run().copied.count == 0)
    }

    @Test func aVersionedSetCannotBecomeAMirror() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("1", to: "one")
        _ = await backup.run()
        backup.saved.strategy = .mirror
        #expect(await backup.run().failure as? RunFailure == .strategyNeedsNewBackupSet)

        let other = try BackupFixture(.incremental)
        try other.write("1", to: "one")
        _ = await other.run()
        other.saved.strategy = .versioned
        #expect(await other.run().status == .complete)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ProtectionTests {
    @Test(arguments: [
        (999, 100_000, false), (1_000, 100_000, true),
        (99, 1_000, false), (100, 1_000, true),
        (19, 20, false), (20, 20, true), (20, 200, true), (20, 201, false),
    ]) func limits(_ affected: Int, _ previous: Int, _ isHeld: Bool) {
        #expect(Protection.exceedsLimits(affected, of: previous) == isHeld)
    }

    private func start(_ strategy: Strategy, files: Int) async throws -> BackupFixture {
        let backup = try BackupFixture(strategy)
        for index in 0..<files { try backup.write("old", to: "\(index)") }
        #expect(await backup.run().status == .complete)
        return backup
    }

    @Test func manyDeletionsWaitWhileNewFilesContinue() async throws {
        let backup = try await start(.mirror, files: 30)
        for index in 0..<19 { try backup.remove("\(index)") }
        try backup.write("changed", to: "20")
        try backup.write("new", to: "folder/new")
        let before = try backup.current()

        let held = await backup.run()
        #expect(held.status == .omissions)
        #expect(held.held[path("S")]?.affected == 20)
        #expect(held.omissions.count == 20)
        #expect(held.omissions.allSatisfy { $0.reason == .awaitingConfirmation })
        #expect(held.copied.files == 1 && held.deleted.count == 0)
        #expect(try backup.current() == before.merging(["folder": "folder", "folder/new": "file new"]) { $1 })
        try await backup.requireConsistency()
        // Without an answer, it stays like this.
        #expect(await backup.run().held.count == 1)

        // One more change since the user looked does not matter.
        try backup.remove("25")
        let confirmed = await backup.run(approval: Approval(affected: 20))
        #expect(confirmed.status == .complete)
        #expect(confirmed.deleted.files == 20)
        #expect(try backup.current() == backup.contents(of: backup.source))
    }

    @Test func nineteenDeletionsNeedNoConfirmation() async throws {
        let backup = try await start(.mirror, files: 19)
        for index in 0..<18 { try backup.remove("\(index)") }
        #expect(await backup.run().status == .complete)
        #expect(try backup.current().count == 1)
    }

    /// The copies stay where they are, so there is nothing to protect.
    @Test func anIncrementalPresetNeverWaitsForDeletions() async throws {
        let backup = try await start(.incremental, files: 30)
        for index in 0..<25 { try backup.remove("\(index)") }
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(report.deleted.files == 25)
        #expect(try backup.current().count == 30)
    }

    /// Size and time are the same, so only the checksum shows it, long after the plan was made.
    @Test func hiddenChangesCountToo() async throws {
        let backup = try BackupFixture(.mirror), time = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<40 { try backup.write("old", to: "\(index)", modified: time) }
        _ = await backup.run()
        for index in 0..<40 { try backup.write("new", to: "\(index)", modified: time) }
        let report = await backup.run()
        #expect(report.status == .omissions)
        #expect(report.replaced.files == 19)
        #expect(report.omissions.count == 21)
        #expect(await backup.run(approval: Approval(affected: 40)).status == .complete)
        #expect(try backup.current().values.allSatisfy { $0 == "file new" })
    }

    @Test func aPackageIsHeldAsAWhole() async throws {
        let backup = try await start(.mirror, files: 30)
        try backup.write("1", to: "Note.rtfd/a")
        _ = await backup.run()
        try backup.write("2, new", to: "Note.rtfd/a")
        try backup.write("3", to: "Note.rtfd/b")
        for index in 0..<30 { try backup.remove("\(index)") }
        let report = await backup.run()
        #expect(report.omissions.contains { $0.item.fullPath == path("S/Note.rtfd") && $0.reason == .awaitingConfirmation })
        #expect(try backup.current()["Note.rtfd/a"] == "file 1")
        #expect(try backup.current()["Note.rtfd/b"] == nil)
    }

    /// The plan knew of one change, and the rest happened while the package was being copied.
    @Test func aPackageThatChangesALotMeanwhileIsHeld() async throws {
        let backup = try BackupFixture(.mirror)
        for index in 0..<40 { try backup.write("old", to: "Note.rtfd/\(index)") }
        _ = await backup.run()
        try backup.write("changed", to: "Note.rtfd/0")
        let before = try backup.current(), isDone = Mutex(false)
        let report = await backup.run { point in
            guard case .staged = point, !isDone.withLock({ let old = $0; $0 = true; return old }) else { return }
            for index in 1..<20 { try backup.write("overwritten", to: "Note.rtfd/\(index)") }
            for index in 20..<39 { try backup.remove("Note.rtfd/\(index)") }
        }
        #expect(report.omissions.map(\.reason) == [.awaitingConfirmation])
        #expect(try backup.current() == before)
        #expect(await backup.run(approval: Approval(affected: 39)).status == .complete)
        #expect(try backup.current() == backup.contents(of: backup.source))
    }

    @Test func anEmptySourceDeletesNothingUntilConfirmed() async throws {
        let backup = try await start(.mirror, files: 3)
        for index in 0..<3 { try backup.remove("\(index)") }
        let report = await backup.run()
        #expect(report.status == .omissions)
        #expect(report.deletionBlocks == [path("S"): .sourceEmpty])
        #expect(try backup.current().count == 3)
        #expect(await backup.run(approval: Approval(allowsEmptySource: true)).status == .complete)
        #expect(try backup.current().isEmpty)
        #expect(await backup.run().status == .complete)
    }

    @Test func anotherFolderReplacesNothingUntilConfirmed() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["same", "changed", "deleted"] { try backup.write("old", to: name) }
        _ = await backup.run()
        try FileManager.default.moveItem(at: backup.source, to: backup.root.appending(path: "elsewhere"))
        try backup.write("something else", to: "changed")
        try backup.write("old", to: "same")
        try backup.write("new", to: "new")
        let report = await backup.run()
        #expect(report.status == .omissions)
        #expect(report.deletionBlocks == [path("S"): .sourceReplaced])
        #expect(try backup.current() == ["same": "file old", "changed": "file old", "deleted": "file old", "new": "file new"])

        let approval = Approval(allowsNewFolder: true)
        #expect(try await !backup.coordinator(approval: approval).preview().sources[0].deletions.isEmpty)
        #expect(await backup.run(approval: approval).status == .complete)
        #expect(try backup.current() == ["same": "file old", "changed": "file something else", "new": "file new"])
        #expect(await backup.run().status == .complete)
    }

    @Test func anIncompleteScanDeletesNothing() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("1", to: "closed/file")
        try backup.write("2", to: "deleted")
        _ = await backup.run()
        try backup.remove("deleted")
        let closed = backup.source.appending(path: "closed").path
        chmod(closed, 0)
        let report = await backup.run()
        chmod(closed, 0o755)
        #expect(report.failure as? RunFailure == .incompleteScan)
        #expect(try backup.current()["deleted"] == "file 2")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current()["deleted"] == nil)
    }

    @Test func aFileThatIsBackBeforeItsDeletionIsKept() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["back", "gone"] { try backup.write("old", to: name) }
        _ = await backup.run()
        for name in ["back", "gone"] { try backup.remove(name) }
        try backup.write("new", to: "new")
        let report = await backup.run { point in
            if case .staged = point { try backup.write("old", to: "back") }
        }
        #expect(report.deleted.files == 1)
        #expect(try backup.current() == ["back": "file old", "new": "file new"])
    }
}

@Suite(.timeLimit(.minutes(1))) struct OutsideChangeTests {
    /// Each copy is changed by someone, and its original as well.
    @Test(arguments: Strategy.allCases) func changedCopiesAreLeftAlone(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        let names = ["edited", "deleted", "replaced", "edited, gone", "deleted, gone"]
        for name in names { try backup.write("old", to: name) }
        _ = await backup.run()
        func copy(_ name: String) -> URL { backup.set.appending(path: "Current/S/\(name)") }
        for name in ["edited", "edited, gone"] { try Data("theirs, edited".utf8).write(to: copy(name)) }
        for name in ["deleted", "deleted, gone", "replaced"] { try FileManager.default.removeItem(at: copy(name)) }
        symlink("somewhere", copy("replaced").path)
        for name in names.prefix(3) { try backup.write("mine, new", to: name) }
        for name in names.suffix(2) { try backup.remove(name) }

        let report = await backup.run()
        #expect(report.status == .omissions)
        let current = try backup.current()
        #expect(current["edited"] == "file theirs, edited")
        #expect(current["edited, gone"] == "file theirs, edited")
        #expect(current["replaced"] == "link to somewhere")
        // Nothing is lost by publishing where nothing is.
        #expect(current["deleted"] == "file mine, new")
        let isKept = strategy == .incremental
        #expect(Set(report.omissions.map(\.item.fullPath)) == Set((["edited", "replaced"] + (isKept ? [] : ["edited, gone"])).map { path("S/\($0)") }))
        #expect(report.omissions.allSatisfy { $0.reason == .destinationChanged })
        #expect(Set(report.missingCopies.map(\.fullPath)) == Set((["deleted"] + (isKept ? [] : ["deleted, gone"])).map { path("S/\($0)") }))

        // Once the user has moved them away, everything is backed up again.
        for name in ["edited", "edited, gone", "replaced"] { try FileManager.default.removeItem(at: copy(name)) }
        let last = await backup.run()
        #expect(last.status == .complete)
        #expect(try backup.current() == backup.contents(of: backup.source))
    }

    @Test func aFolderThatCannotBeRemovedStopsNothingElse() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["keep", "gone/a"] { try backup.write("x", to: name) }
        _ = await backup.run()
        try backup.remove("gone")
        try backup.write("more", to: "more")
        let folder = backup.set.appending(path: "Current/S/gone").path
        #expect(chflags(folder, UInt32(UF_IMMUTABLE)) == 0)
        let report = await backup.run()
        #expect(chflags(folder, 0) == 0)
        #expect(report.status == .omissions, "\(String(describing: report.failure))")
        #expect(try backup.current()["more"] == "file more")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == ["keep": "file x", "more": "file more"])
    }

    @Test func aFolderKeepsItsEntryWhileAStrangeCopyIsInIt() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["folder/edited", "folder/plain"] { try backup.write("old", to: name) }
        try backup.write("x", to: "x")
        _ = await backup.run()
        try Data("theirs, edited".utf8).write(to: backup.set.appending(path: "Current/S/folder/edited"))
        try backup.remove("folder")
        let report = await backup.run()
        #expect(report.status == .omissions)
        #expect(try backup.current() == ["folder": "folder", "folder/edited": "file theirs, edited", "x": "file x"])
        #expect(try await Set(backup.state(of: #require(report.run)).keys) == ["folder", "folder/edited", "x"])
    }
}

@Suite(.timeLimit(.minutes(1))) struct OmissionTests {
    @Test func anUnreadableFileShowsItsOlderVersionUntilItIsAccepted() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("old", to: "locked")
        try backup.write("x", to: "deleted")
        _ = await backup.run()
        try backup.write("new, longer", to: "locked")
        try backup.remove("deleted")
        let locked = backup.source.appending(path: "locked").path
        chmod(locked, 0)

        let report = await backup.run()
        #expect(report.status == .omissions)
        let omission = try #require(report.omissions.first)
        #expect(omission.reason == .unreadable(errno: EACCES) && !omission.isAccepted)
        #expect(omission.olderVersion?.firstRun == 1)
        // Confirmed deletions are carried out all the same.
        #expect(try await backup.state(of: #require(report.run)) == ["locked": "file old"])
        let recorded = try await backup.catalog().omissions(in: #require(report.run))
        #expect(recorded.map(\.fallback) == [omission.olderVersion?.id])

        backup.saved.acceptedOmissions = [path("S/locked")]
        let accepted = await backup.run()
        #expect(accepted.status == .complete)
        #expect(accepted.omissions.map(\.isAccepted) == [true])
        #expect(try await backup.catalog().omissions(in: #require(accepted.run)).map(\.isAccepted) == [true])
        chmod(locked, 0o644)
        #expect(await backup.run().omissions.isEmpty)
        #expect(try backup.current() == ["locked": "file new, longer"])
    }

    /// The version was archived before, so the state would not show the file without it.
    @Test func aFileThatCameBackUnreadableShowsItsArchivedVersion() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("old", to: "file")
        try backup.write("x", to: "x")
        _ = await backup.run()
        try backup.remove("file")
        _ = await backup.run()
        try backup.write("new", to: "file")
        chmod(backup.source.appending(path: "file").path, 0)
        let report = await backup.run()
        #expect(report.status == .omissions)
        #expect(try await backup.state(of: #require(report.run)) == ["x": "file x", "file": "file old"])
    }

    @Test func aDecisionThatIsStillOpenCannotBeAccepted() async throws {
        let backup = try BackupFixture(.mirror)
        for index in 0..<30 { try backup.write("old", to: "folder/\(index)") }
        _ = await backup.run()
        for index in 0..<25 { try backup.write("changed", to: "folder/\(index)") }
        backup.saved.acceptedOmissions = [path("S/folder")]
        let report = await backup.run()
        #expect(report.status == .omissions)
        #expect(report.omissions.allSatisfy { !$0.isAccepted })
    }
}

@Suite(.timeLimit(.minutes(1))) struct PauseTests {
    @Test func aPauseInTheMiddleOfAFileLosesNothing() async throws {
        let backup = try BackupFixture(.versioned)
        // More than one block, so that the pause meets a file that is half copied.
        let big = String(repeating: "0123456789abcdef", count: 600_000)
        try backup.write(big, to: "big")
        for index in 0..<6 { try backup.write("\(index)", to: "\(index)") }
        let coordinator = Mutex<RunCoordinator?>(nil), blocks = Mutex(0), files = Mutex(0), isPaused = Mutex(false)
        let bigPath = path("S/big")
        let paused = backup.coordinator(hook: { point in
            switch point {
            case .staged: files.withLock { $0 += 1 }
            case .reading(bigPath):
                guard blocks.withLock({ $0 += 1; return $0 }) == 2 else { return }
                // By then, everything else is ready to be published.
                while files.withLock({ $0 }) < 6 { usleep(1_000) }
                Task.detached {
                    await coordinator.withLock { $0 }?.pause()
                    isPaused.withLock { $0 = true }
                }
                while coordinator.withLock({ $0 })?.isPaused != true { usleep(1_000) }
            default: break
            }
        })
        coordinator.withLock { $0 = paused }
        let run = Task { await paused.run() }
        while !isPaused.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }

        // What was ready is safe already, and nothing moves.
        #expect(try backup.current().keys.sorted() == (0..<6).map(String.init))
        let count = blocks.withLock { $0 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(blocks.withLock { $0 } == count)
        #expect(try await backup.catalog().latestRun()?.journalBatch == 1)

        paused.resume()
        let report = await run.value
        #expect(report.status == .complete)
        #expect(try backup.current()["big"] == "file " + big)
        // The file went on where it had stopped.
        #expect(blocks.withLock { $0 } < 8)
        try await backup.requireConsistency()
    }

    @Test func aPausedRunCanBeStopped() async throws {
        let backup = try BackupFixture(.mirror)
        for index in 0..<5 { try backup.write("\(index)", to: "\(index)") }
        let coordinator = backup.coordinator()
        await coordinator.pause()
        let run = Task { await coordinator.run() }
        try await Task.sleep(for: .milliseconds(300))
        run.cancel()
        #expect(await run.value.status == .canceled)
        #expect(await backup.run().status == .complete)
        try await backup.requireConsistency()
    }

    @Test(arguments: [1, 10]) func aDestinationThatComesBackIsUsedAgain(_ published: Int) async throws {
        let place = try BackupFixture(.versioned)
        let image = try DiskImage(in: place.root)
        let backup = try BackupFixture(.versioned, destination: image.mount)
        for index in 0..<20 { try backup.write("old \(index)", to: "\(index)") }
        for index in 0..<200 { try backup.write("same \(index)", to: "same/\(index)") }
        #expect(await backup.run().status == .complete)
        for index in 0..<20 { try backup.write("new, \(index)", to: "\(index)") }
        let count = Mutex(0)
        let coordinator = backup.coordinator(batchSize: 6, reconnects: Array(repeating: .milliseconds(200), count: 200), hook: { point in
            guard case .published = point, count.withLock({ $0 += 1; return $0 }) == published else { return }
            try image.detach()
            Task.detached {
                try await Task.sleep(for: .milliseconds(150))
                try image.attach()
            }
        })
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(String(describing: report.failure))")
        #expect(try backup.current() == backup.contents(of: backup.source))
        #expect(try await backup.state(of: 1)["3"] == "file old 3")
        try await backup.requireConsistency()
        #expect(await backup.run().copied.count == 0)
    }

    @Test func aFileThatIsBusyForAMomentIsTriedAgain() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("text", to: "file")
        let attempts = Mutex(0)
        let report = await backup.run { point in
            guard case .reading(let path) = point, attempts.withLock({ $0 += 1; return $0 }) < 4 else { return }
            throw SourceError.failed(path, errno: EBUSY)
        }
        #expect(report.status == .complete)
        #expect(try backup.current() == ["file": "file text"])
    }
}
