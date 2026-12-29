import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// Whole runs with files that `FakeCloud` has offloaded.
@Suite(.timeLimit(.minutes(3))) struct CloudDownloadTests {
    /// Writes files with a text of their own and offloads them.
    private func offload(_ names: [String], in backup: BackupFixture, size: Int = 10) throws {
        for name in names {
            try backup.write(text(name, size), to: name)
            try backup.offload(name)
        }
    }

    private func text(_ name: String, _ size: Int = 10) -> String { String((name + String(repeating: ".", count: size)).prefix(size)) }

    private func reasons(_ report: RunReport) -> [String: RunReport.Reason] {
        Dictionary(uniqueKeysWithValues: report.omissions.map { ($0.item.fullPath.description, $0.reason) })
    }

    private func lastProgress(of coordinator: RunCoordinator) async -> RunProgress {
        var last = RunProgress()
        for await progress in coordinator.progress { last = progress }
        return last
    }

    // MARK: Modes

    @Test func savingSpaceFetchesBacksUpAndReleases() async throws {
        let backup = try BackupFixture(.versioned)
        backup.cloud.change { $0.timeShift = 80 }
        try backup.write("here", to: "local")
        try offload(["online", "sub/online"], in: backup)
        let before = try backup.source.appending(path: "local").status
        let report = await backup.run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(try backup.current() == [
            "local": "file here", "online": "file \(text("online"))", "sub": "folder", "sub/online": "file \(text("sub/online"))",
        ])
        #expect(try backup.isOffloaded("online") && backup.isOffloaded("sub/online"))
        #expect(try backup.source.appending(path: "local").status == before)
        #expect(report.downloaded == .init(files: 2, bytes: 20) && report.released == report.downloaded)
        #expect(report.keptDownloads.isEmpty)
        #expect(backup.cloud.released.sorted() == ["online", "online"])
        try await backup.requireConsistency()

        // The catalog knows the file as it was left.
        let catalog = try backup.catalog(), source = try await catalog.sources()[0].id
        let version = try #require(try await catalog.openEntry(at: path("online"), source: source)?.version)
        let now = try backup.source.appending(path: "online").status
        #expect(version.sourceStatusChangedNanoseconds == now.statusChangedNanoseconds && version.sourceInode == now.inode)

        let second = await backup.run()
        #expect(second.status == .complete && second.copied.count == 0 && second.catalogUpdates == 0)
        #expect(second.planned.toVerify.count == 0)
        #expect(backup.cloud.requested.count == 2)
    }

    @Test func everyStepOfAFileIsReported() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("here", to: "local")
        try offload(["online"], in: backup)
        let first = backup.coordinator()
        #expect(await first.run().status == .complete)
        func steps(_ name: String, _ activity: [Activity]) throws -> [String] {
            try activity.filter { try $0.path == RelativePath("S/" + name) }.map { String("\($0.step)".prefix { $0 != "(" }) }
        }
        let activity = first.takeActivity()
        #expect(try steps("local", activity) == ["copying", "copied", "placed"])
        #expect(try steps("online", activity) == ["downloading", "downloaded", "copying", "copied", "placed", "released"])
        let phases = activity.compactMap { if case .phase(let phase) = $0.step { phase } else { nil } }
        #expect(phases == [.preparing, .scanning, .copying, .finishing])
        #expect(activity.contains { $0.step == .recorded(1) })
        #expect(first.takeActivity().isEmpty)

        try backup.write("here, changed", to: "local")
        let second = backup.coordinator()
        #expect(await second.run().status == .complete)
        let run = try #require(try await backup.catalog().latestRun())
        #expect(second.takeActivity().contains { $0.step == .placed(previous: .versions(run.id)) })

        try backup.remove("local")
        let third = backup.coordinator()
        _ = await third.run()
        #expect(try steps("local", third.takeActivity()) == ["deleted"])
    }

    @Test(arguments: [false, true]) func keepingLocalFetchesAndReleasesNothing(_ replacesFiles: Bool) async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.cloudMode = .keepLocal
        backup.cloud.change { $0.replacesFiles = replacesFiles }
        try offload(["online"], in: backup)
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(report.downloaded.files == 1 && report.released.files == 0 && report.keptDownloads.isEmpty)
        #expect(try backup.current() == ["online": "file \(text("online"))"])
        #expect(try !backup.isOffloaded("online"))
        #expect(backup.cloud.released.isEmpty)
        // Its new identity is known, so nothing has to be compared.
        #expect(await backup.run().planned.toVerify.count == 0)
    }

    @Test func localOnlyRequestsNothing() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("old", to: "known")
        _ = await backup.run()
        backup.saved.cloudMode = .localOnly
        try backup.offload("known")
        try backup.write("here", to: "local")
        try offload(["online"], in: backup)
        let report = await backup.run()
        #expect(reasons(report) == ["S/online": .onlineOnly])
        #expect(try backup.current() == ["known": "file old", "local": "file here"])
        #expect(backup.cloud.requested.isEmpty)
    }

    @Test func aChangedOnlineFileReplacesItsVersion() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("old", to: "file")
        _ = await backup.run()
        try backup.write("new, longer", to: "file")
        try backup.offload("file")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current() == ["file": "file new, longer"])
        #expect(try backup.archived("Versions") == ["file": "file old"])
        #expect(try backup.isOffloaded("file"))
        try await backup.requireConsistency()
    }

    // MARK: Queue

    /// The download arrives only once every local file is in `Current`. If they waited for it, the run would
    /// never end.
    @Test func aStalledDownloadDoesNotDelayLocalFiles() async throws {
        let backup = try BackupFixture(.mirror)
        backup.cloud.change { $0.stalled = ["stuck"] }
        try offload(["stuck", "Note.rtfd/stuck"], in: backup)
        try backup.write("text", to: "Note.rtfd/text")
        for index in 0..<100 { try backup.write("\(index)", to: "local/\(index)") }
        try backup.write("text", to: "Local.rtfd/text")
        let published = Mutex<Set<RelativePath>>([])
        let report = await backup.coordinator(batchSize: 1, hook: { point in
            guard case .published(let path) = point, "\(path)".hasPrefix("S/local/") || "\(path)".hasPrefix("S/Local") else { return }
            guard published.withLock({ $0.insert(path); return $0.count }) == 101 else { return }
            for name in ["stuck", "Note.rtfd/stuck"] { try backup.cloud.deliver(backup.source.appending(path: name)) }
        }).run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(report.downloaded.files == 2 && report.released.files == 2)
        try await backup.requireConsistency()
    }

    @Test func aDownloadThatNeverArrivesIsAnOmission() async throws {
        let backup = try BackupFixture(.mirror)
        backup.cloud.change { $0.stalled = ["stuck"] }
        try offload(["stuck", "fine"], in: backup)
        let report = await backup.coordinator(downloadTime: .milliseconds(200)).run()
        #expect(report.status == .omissions)
        #expect(reasons(report) == ["S/stuck": .downloadStalled])
        #expect(try backup.current() == ["fine": "file \(text("fine"))"])
        // Whoever gets it later, Glider does not release it.
        #expect(backup.cloud.released == ["fine"])
        #expect(report.keptDownloads.isEmpty)
    }

    @Test func aTotalFarAboveTheBudgetFinishes() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.downloadBudget = 3_500
        try offload((0..<60).map { "\($0)" }, in: backup, size: 1_000)
        let report = await backup.run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(report.released == .init(files: 60, bytes: 60_000))
        #expect(backup.cloud.mostOccupied <= 3_000)
        #expect(try backup.current().count == 60)
        try await backup.requireConsistency()
    }

    @Test func aFileLargerThanTheBudgetIsSetAside() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.downloadBudget = 1_000
        try offload(["a", "z"], in: backup, size: 900)
        try offload(["large"], in: backup, size: 1_001)
        let report = await backup.run()
        #expect(reasons(report) == ["S/large": .exceedsDownloadBudget(needed: 1_001)])
        #expect(try backup.current().keys.sorted() == ["a", "z"])
        #expect(!backup.cloud.requested.contains("large"))
        backup.saved.downloadBudget = 2_000
        #expect(await backup.run().status == .complete)
        try await backup.requireConsistency()
    }

    @Test func theReserveOfFreeSpaceIsKept() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.freeSpaceReserve = 5_000
        backup.cloud.change { $0.space = 7_000 }
        try offload((0..<20).map { "\($0)" }, in: backup, size: 900)
        try offload(["large"], in: backup, size: 2_001)
        let report = await backup.run()
        #expect(reasons(report) == ["S/large": .notEnoughLocalSpace(needed: 2_001)])
        #expect(backup.cloud.mostOccupied <= 2_000)
        #expect(report.released.files == 20)
    }

    @Test func filesThatStayFillTheReserveOnlyOnce() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.cloudMode = .keepLocal
        backup.saved.freeSpaceReserve = 5_000
        backup.cloud.change { $0.space = 7_000 }
        try offload((0..<5).map { "\($0)" }, in: backup, size: 900)
        let report = await backup.run()
        #expect(report.status == .omissions)
        #expect(report.downloaded.files == 2)
        #expect(Set(report.omissions.map(\.reason)) == [.notEnoughLocalSpace(needed: 900)])
    }

    @Test func thePresetLimitsDownloadsAtOnce() async throws {
        let backup = try BackupFixture(.mirror)
        let names = (0..<9).map { "\($0)" }
        backup.saved.concurrency.downloads = 2
        backup.cloud.change { $0.stalled = Set(names) }
        try offload(names, in: backup)
        let delivered = Mutex<Set<RelativePath>>([])
        let report = await backup.run { point in
            guard case .downloading(let path) = point else { return }
            try delivered.withLock { delivered in
                #expect(backup.cloud.requested.count - delivered.count <= 2)
                try backup.cloud.deliver(backup.source.appending(path: "\(path.belowSource!)"))
                delivered.insert(path)
            }
        }
        #expect(report.status == .complete, "\(report.omissions)")
    }

    @Test func aFailedDownloadIsTriedAgain() async throws {
        let backup = try BackupFixture(.mirror)
        backup.cloud.change { $0.failing = ["broken"] }
        try offload(["broken", "fine"], in: backup)
        let report = await backup.run()
        guard case .downloadFailed(let answer)? = reasons(report)["S/broken"] else { Issue.record("\(report.omissions)"); return }
        #expect(answer.contains("NSCocoaErrorDomain") && !answer.contains("broken"))
        #expect(backup.cloud.requested.filter { $0 == "broken" }.count == 4)
        #expect(try backup.current().keys.sorted() == ["fine"])
    }

    /// Without this, thousands of files would each use up their time if the Mac is offline.
    @Test func manyFailuresInARowEndTheDownloads() async throws {
        let backup = try BackupFixture(.mirror)
        let names = (0..<200).map { "\($0)" }
        backup.cloud.change { $0.failing = Set(names) }
        try offload(names, in: backup)
        try backup.write("here", to: "local")
        let report = await backup.run()
        #expect(report.status == .omissions && report.omissions.count == 200)
        #expect(report.omissions.contains { $0.reason == .iCloudNotAvailable })
        #expect(backup.cloud.requested.count < 20)
        #expect(try backup.current() == ["local": "file here"])
    }

    /// macOS offloads a file between scan and copy. It is fetched, but it was on this Mac before.
    @Test func aFileOffloadedDuringTheRunIsFetchedAndStays() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.concurrency.smallCopies = 1
        for name in ["a", "b"] { try backup.write(name, to: name) }
        let first = Mutex<String?>(nil)
        let coordinator = backup.coordinator(hook: { point in
            guard case .reading(let path) = point else { return }
            try first.withLock { first in
                guard first == nil else { return }
                first = "\(path)" == "S/a" ? "b" : "a"
                try backup.offload(first!)
            }
        })
        let report = await coordinator.run()
        let progress = await lastProgress(of: coordinator)
        #expect(progress.filesDone == 2 && progress.filesTotal == 2 && progress.bytesDone == 2)
        let other = try #require(first.withLock { $0 })
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(try backup.current() == ["a": "file a", "b": "file b"])
        #expect(report.keptDownloads.map { [$0.key.fullPath.description: $0.value] } == [["S/\(other)": .wasLocal]])
        #expect(try !backup.isOffloaded(other))
    }

    // MARK: Pause and stop

    @Test func aPauseStopsTheClockOfADownload() async throws {
        let backup = try BackupFixture(.mirror)
        backup.cloud.change { $0.stalled = ["stuck"] }
        try offload(["stuck", "next"], in: backup)
        backup.saved.concurrency.downloads = 1
        let (reached, signal) = AsyncStream<Void>.makeStream()
        let isPaused = Mutex(false)
        let coordinator = backup.coordinator(downloadTime: .seconds(2), hook: { point in
            guard case .downloading = point, !isPaused.withLock({ $0 }) else { return }
            signal.yield()
            while !isPaused.withLock({ $0 }) { usleep(1_000) }
        })
        async let running = coordinator.run()
        _ = await reached.first { _ in true }
        await coordinator.pause()
        isPaused.withLock { $0 = true }
        try await Task.sleep(for: .seconds(3))
        try backup.cloud.deliver(backup.source.appending(path: "stuck"))
        try await Task.sleep(for: .milliseconds(300))
        let copy = backup.set.appending(path: "Current/S/stuck").path
        #expect(!FileManager.default.fileExists(atPath: copy))
        coordinator.resume()
        let report = await running
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(report.released.files == 2)
    }

    @Test func aStopDoesNotWaitForDownloads() async throws {
        let backup = try BackupFixture(.mirror)
        backup.cloud.change { $0.stalled = ["stuck"] }
        try backup.write("here", to: "local")
        try offload(["stuck"], in: backup)
        let run = Mutex<Task<RunReport, Never>?>(nil)
        let coordinator = backup.coordinator(batchSize: 1, hook: { point in
            // The local file is safe by then, or the end of the run takes care of it.
            if case .downloading = point { run.withLock { $0?.cancel() } }
        })
        let task = Task { await coordinator.run() }
        run.withLock { $0 = task }
        let report = await task.value
        #expect(report.status == .canceled)
        #expect(!FileManager.default.fileExists(atPath: backup.set.appending(path: "Current/S/stuck").path))
        #expect(report.keptDownloads.map(\.value) == [.unfinished])
        try await backup.requireConsistency()

        // It arrives afterwards. For the next run, it is a file on this Mac like any other.
        try backup.cloud.deliver(backup.source.appending(path: "stuck"))
        #expect(await backup.run().status == .complete)
        #expect(backup.cloud.released.isEmpty)
        #expect(try backup.current().count == 2)
    }

    @Test func onlyCopiedFilesCountAsDone() async throws {
        let backup = try BackupFixture(.mirror)
        backup.cloud.change { $0.stalled = ["stuck 1", "stuck 2", "stuck 3"] }
        try backup.write("here", to: "local")
        try offload(["online", "stuck 1", "stuck 2", "stuck 3"], in: backup)
        let batches = Mutex(0)
        let coordinator = backup.coordinator(hook: { if case .journaling = $0 { batches.withLock { $0 += 1 } } })
        let run = Task { await coordinator.run() }
        var last = RunProgress()
        for await progress in coordinator.progress {
            last = progress
            guard progress.filesDone == 2, !run.isCancelled else { continue }
            // They count before their batch is full.
            #expect(batches.withLock { $0 } == 0)
            run.cancel()
        }
        #expect(await run.value.status == .canceled)
        // The stop ends three downloads, and none of them is a backup.
        #expect(last.filesDone == 2 && last.filesTotal == 5)
        #expect(last.bytesDone == 14 && last.bytesTotal == 44)
        #expect(try backup.current().count == 2)
    }

    // MARK: Packages

    @Test func aPackageIsFetchedAndPublishedAsAWhole() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("text", to: "docs/Note.rtfd/local")
        try offload(["docs/Note.rtfd/1", "docs/Note.rtfd/sub/2"], in: backup)
        let published = Mutex<[Int: Int]>([:]), batch = Mutex(0)
        let report = await backup.coordinator(batchSize: 1, hook: { point in
            if case .journaled(let number) = point { batch.withLock { $0 = number } }
            if case .published(let path) = point, "\(path)".contains("Note.rtfd") {
                let number = batch.withLock { $0 }
                published.withLock { $0[number, default: 0] += 1 }
            }
        }).run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(published.withLock { Array($0.values) } == [3])
        #expect(report.released.files == 2)
        #expect(try backup.isOffloaded("docs/Note.rtfd/1") && backup.isOffloaded("docs/Note.rtfd/sub/2"))
        #expect(try !backup.isOffloaded("docs/Note.rtfd/local"))
        try await backup.requireConsistency()
        #expect(await backup.run().copied.count == 0)
    }

    @Test(arguments: ["stalled", "failing"]) func aPackageThatLacksAFileIsNotPublished(_ problem: String) async throws {
        let backup = try BackupFixture(.versioned)
        for name in ["Note.rtfd/a", "Note.rtfd/b", "Note.rtfd/c"] { try backup.write("old", to: name) }
        _ = await backup.run()
        let before = try backup.current()
        try backup.write("new, longer", to: "Note.rtfd/a")
        try offload(["Note.rtfd/b", "Note.rtfd/c"], in: backup)
        backup.cloud.change { if problem == "stalled" { $0.stalled = ["c"] } else { $0.failing = ["c"] } }
        let report = await backup.coordinator(downloadTime: .milliseconds(200)).run()
        #expect(report.omissions.map(\.item.fullPath) == [path("S/Note.rtfd")])
        #expect(try backup.current() == before)
        // It was fetched for nothing, but it is not in the backup.
        #expect(backup.cloud.released.isEmpty)
        #expect(try report.keptDownloads.map(\.value) == (backup.isOffloaded("Note.rtfd/b") ? [] : [.unfinished]))
        try await backup.requireConsistency()

        backup.cloud.change { $0 = .init() }
        #expect(await backup.run().status == .complete)
        #expect(try backup.current()["Note.rtfd/a"] == "file new, longer")
        #expect(try backup.current()["Note.rtfd/c"] == "file \(text("Note.rtfd/c"))")
        try await backup.requireConsistency()
    }

    @Test func aPackageNeedsRoomForAllOfItsFiles() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.downloadBudget = 1_500
        try offload(["Note.rtfd/1", "Note.rtfd/2", "single"], in: backup, size: 1_000)
        let report = await backup.run()
        #expect(reasons(report) == ["S/Note.rtfd": .exceedsDownloadBudget(needed: 2_000)])
        #expect(backup.cloud.requested == ["single"])
        #expect(try backup.current().keys.sorted() == ["single"])
    }

    @Test func withoutDownloadsAPackageIsWholeOrLeftOut() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.cloudMode = .localOnly
        for name in ["Note.rtfd/a", "Note.rtfd/b"] { try backup.write("old", to: name) }
        #expect(await backup.run().status == .complete)
        // What is only online is in the backup already, so the package is still complete.
        try backup.offload("Note.rtfd/a")
        try backup.write("new, longer", to: "Note.rtfd/b")
        #expect(await backup.run().status == .complete)
        #expect(try backup.current()["Note.rtfd/b"] == "file new, longer")

        try backup.write("newest, much longer", to: "Note.rtfd/b")
        try offload(["Note.rtfd/c"], in: backup)
        let report = await backup.run()
        #expect(reasons(report) == ["S/Note.rtfd": .onlineOnly])
        #expect(try backup.current()["Note.rtfd/b"] == "file new, longer")
        #expect(backup.cloud.requested.isEmpty)
    }

    @Test func aPackageOffloadedDuringTheRunIsStillWhole() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.concurrency.smallCopies = 1
        for name in ["a", "b", "c"] { try backup.write(name, to: "Note.rtfd/\(name)") }
        let isDone = Mutex(false)
        let report = await backup.run { point in
            guard case .staged(let path) = point, !isDone.withLock({ let old = $0; $0 = true; return old }) else { return }
            for name in ["a", "b", "c"] where path.name != Array(name.utf8)[...] { try backup.offload("Note.rtfd/\(name)") }
        }
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(try backup.current().count == 4)
        #expect(backup.cloud.released.isEmpty)
        #expect(report.keptDownloads.count == 2 && report.keptDownloads.allSatisfy { $0.value == .wasLocal })
    }

    // MARK: Packages that exist only in iCloud as a whole

    private func writePackage(_ name: String = "Note.rtfd", in backup: BackupFixture, size: Int = 10) throws {
        for file in ["\(name)/1", "\(name)/sub/2"] { try backup.write(text(file, size), to: file) }
    }

    @Test(arguments: [Strategy.mirror, .incremental, .versioned])
    func anUnchangedOffloadedPackageIsLeftAlone(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        try writePackage(in: backup)
        try backup.write("here", to: "local")
        #expect(await backup.run().status == .complete)
        let before = try backup.current()
        for mode in [CloudMode.saveSpace, .keepLocal, .localOnly] {
            backup.saved.cloudMode = mode
            try backup.offload("Note.rtfd")
            let report = await backup.run()
            #expect(report.status == .complete, "\(report.omissions)")
            #expect(report.catalogUpdates == 0 && report.copied.count == 0 && report.planned.removed.count == 0)
        }
        #expect(try backup.current() == before && backup.isOffloaded("Note.rtfd"))
        #expect(backup.cloud.requested.isEmpty)
        try await backup.requireConsistency()
    }

    @Test func aNewOffloadedPackageIsFetchedAndReleasedAsAWhole() async throws {
        let backup = try BackupFixture(.versioned)
        backup.cloud.change { $0.timeShift = 70 }
        try writePackage("docs/Note.rtfd", in: backup)
        try backup.offload("docs/Note.rtfd")
        let published = Mutex<[Int: Int]>([:]), batch = Mutex(0)
        let report = await backup.coordinator(batchSize: 1, hook: { point in
            if case .journaled(let number) = point { batch.withLock { $0 = number } }
            if case .published(let path) = point, "\(path)".contains("Note.rtfd/") {
                let number = batch.withLock { $0 }
                published.withLock { $0[number, default: 0] += 1 }
            }
        }).run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(published.withLock { $0.count } == 1)
        #expect(try backup.current()["docs/Note.rtfd/sub/2"] == "file \(text("docs/Note.rtfd/sub/2"))")
        #expect(backup.cloud.requested == ["Note.rtfd"] && backup.cloud.released == ["Note.rtfd"])
        #expect(report.downloaded == .init(files: 1, bytes: 20) && report.released == report.downloaded)
        #expect(try report.keptDownloads.isEmpty && backup.isOffloaded("docs/Note.rtfd"))
        try await backup.requireConsistency()

        let second = await backup.run()
        #expect(second.status == .complete && second.catalogUpdates == 0)
        #expect(backup.cloud.requested.count == 1)
    }

    @Test func aChangedOffloadedPackageBecomesANewVersion() async throws {
        let backup = try BackupFixture(.versioned)
        try writePackage(in: backup)
        #expect(await backup.run().status == .complete)
        try backup.remove("Note.rtfd/sub")
        try backup.write("new, longer", to: "Note.rtfd/3")
        try backup.offload("Note.rtfd")
        let report = await backup.run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(try backup.current() == [
            "Note.rtfd": "folder", "Note.rtfd/1": "file \(text("Note.rtfd/1"))", "Note.rtfd/3": "file new, longer",
        ])
        #expect(try backup.isOffloaded("Note.rtfd") && report.keptDownloads.isEmpty)
        try await backup.requireConsistency()
        #expect(await backup.run().catalogUpdates == 0)
    }

    @Test func aRenamedOffloadedPackageKeepsItsCopies() async throws {
        let backup = try BackupFixture(.versioned)
        try writePackage(in: backup)
        #expect(await backup.run().status == .complete)
        try backup.rename("Note.rtfd", to: "note.rtfd")
        try backup.offload("note.rtfd")
        let report = await backup.run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(try backup.current().keys.sorted() == ["note.rtfd", "note.rtfd/1", "note.rtfd/sub", "note.rtfd/sub/2"])
        try await backup.requireConsistency()
    }

    @Test func otherModesFetchOrReportAnOffloadedPackage() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.cloudMode = .localOnly
        try backup.write("here", to: "local")
        try writePackage(in: backup)
        try backup.offload("Note.rtfd")
        let report = await backup.run()
        #expect(reasons(report) == ["S/Note.rtfd": .onlineOnly])
        #expect(try backup.cloud.requested.isEmpty && backup.isOffloaded("Note.rtfd") && backup.current().count == 1)

        backup.saved.cloudMode = .keepLocal
        #expect(await backup.run().status == .complete)
        #expect(try backup.current().count == 5 && !backup.isOffloaded("Note.rtfd"))
        #expect(backup.cloud.released.isEmpty)
    }

    @Test func offloadedPackagesShareTheBudget() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.downloadBudget = 5_000
        let names = ["A.rtfd", "B.rtfd", "C.rtfd", "D.rtfd"]
        for name in names {
            try writePackage(name, in: backup, size: 1_000)
            try backup.offload(name)
        }
        #expect(await backup.run().status == .complete)
        #expect(backup.cloud.mostOccupied <= 5_000)
        #expect(try backup.current().count == 16 && names.allSatisfy(backup.isOffloaded))

        // By now, its size is known.
        backup.saved.downloadBudget = 1_500
        try backup.cloud.deliver(backup.source.appending(path: "A.rtfd"))
        try backup.write("new", to: "A.rtfd/3")
        try backup.offload("A.rtfd")
        #expect(reasons(await backup.run()) == ["S/A.rtfd": .exceedsDownloadBudget(needed: 2_000)])
        #expect(backup.cloud.requested.count == 4)
    }

    @Test(arguments: ["stalled", "failing"]) func anOffloadedPackageThatDoesNotArriveKeepsItsCopies(_ problem: String) async throws {
        let backup = try BackupFixture(.versioned)
        try writePackage(in: backup)
        #expect(await backup.run().status == .complete)
        let before = try backup.current()
        try backup.write("new", to: "Note.rtfd/3")
        try backup.offload("Note.rtfd")
        backup.cloud.change { if problem == "stalled" { $0.stalled = ["Note.rtfd"] } else { $0.failing = ["Note.rtfd"] } }
        let report = await backup.coordinator(downloadTime: .milliseconds(200)).run()
        #expect(report.omissions.map(\.item.fullPath) == [path("S/Note.rtfd")])
        #expect(backup.cloud.requested.count == (problem == "stalled" ? 1 : 4))
        #expect(try backup.current() == before)
        try await backup.requireConsistency()

        backup.cloud.change { $0 = .init() }
        #expect(await backup.run().status == .complete)
        #expect(try backup.current().count == 5)
    }

    @Test(arguments: ["edited", "added", "damaged", "not uploaded"])
    func aPackageInDoubtIsNotReleased(_ doubt: String) async throws {
        let backup = try BackupFixture(.versioned)
        try writePackage(in: backup)
        try backup.offload("Note.rtfd")
        if doubt == "not uploaded" { backup.cloud.change { $0.notUploaded = ["Note.rtfd"] } }
        let isDone = Mutex(false)
        let report = await backup.run { point in
            guard case .recorded = point, !isDone.withLock({ let old = $0; $0 = true; return old }) else { return }
            switch doubt {
            case "edited": try backup.write("other text", to: "Note.rtfd/sub/2")
            case "added": try backup.write("more", to: "Note.rtfd/sub/3")
            case "damaged": try Data("x".utf8).write(to: backup.set.appending(path: "Current/S/Note.rtfd/1"))
            default: break
            }
        }
        #expect(backup.cloud.released.isEmpty)
        #expect(try !backup.isOffloaded("Note.rtfd"))
        let reason: RunReport.KeptReason = switch doubt {
        case "damaged": .copyNotConfirmed
        case "not uploaded": .notUploaded
        default: .sourceChanged
        }
        #expect(report.keptDownloads.map(\.value) == [reason])
    }

    @Test func aDamagedFileOfAPackageIsNamed() async throws {
        let backup = try BackupFixture(.versioned)
        try writePackage(in: backup)
        try backup.offload("Note.rtfd")
        let report = await backup.run(checksCompleted: true) { point in
            guard case .recorded = point else { return }
            try Data("x".utf8).write(to: backup.set.appending(path: "Current/S/Note.rtfd/1"))
        }
        #expect(report.keptDownloads.map(\.value) == [.copyDamaged])
        #expect(report.omissions.map(\.item.fullPath) == [path("S/Note.rtfd/1")])
        #expect(report.omissions.map(\.reason) == [.copyDamaged])
    }

    @Test func onlyANewStatusDoesNotKeepAPackage() async throws {
        let backup = try BackupFixture(.versioned)
        try writePackage(in: backup)
        try backup.offload("Note.rtfd")
        let report = await backup.run { point in
            guard case .recorded = point else { return }
            for name in ["Note.rtfd", "Note.rtfd/1"] {
                let path = backup.source.appending(path: name).path
                chmod(path, 0o700)
                chmod(path, name == "Note.rtfd" ? 0o755 : 0o644)
            }
        }
        #expect(report.keptDownloads.isEmpty, "\(report.keptDownloads)")
        #expect(try backup.isOffloaded("Note.rtfd"))
    }

    @Test func aPackageOffloadedAsAWholeDuringTheRunWaitsForTheEnd() async throws {
        let backup = try BackupFixture(.mirror)
        try writePackage(in: backup)
        let isDone = Mutex(false)
        let coordinator = backup.coordinator(hook: { point in
            guard case .staged = point, !isDone.withLock({ let old = $0; $0 = true; return old }) else { return }
            try backup.offload("Note.rtfd")
        })
        let report = await coordinator.run()
        let progress = await lastProgress(of: coordinator)
        #expect(progress.filesDone == progress.filesTotal && progress.bytesDone == progress.bytesTotal)
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(try backup.current().count == 4)
        #expect(backup.cloud.released.isEmpty)
        #expect(report.keptDownloads.map(\.value) == [.wasLocal])
        try await backup.requireConsistency()
    }
}

extension BackupFixture {
    func offload(_ name: String) throws { try cloud.offload(source.appending(path: name)) }
    func isOffloaded(_ name: String) throws -> Bool { try cloud.isOffloaded(source.appending(path: name)) }
}

extension URL {
    var status: FileFacts {
        var info = stat()
        lstat(path, &info)
        return FileFacts(info, kind: .file)
    }
}
