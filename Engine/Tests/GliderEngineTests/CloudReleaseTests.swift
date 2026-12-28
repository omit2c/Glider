import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// Each condition for a release fails on its own, and the local copy stays.
@Suite(.timeLimit(.minutes(3))) struct CloudReleaseTests {
    /// Everything about `file` can go wrong, while `other` shows that releases work.
    private func start() throws -> BackupFixture {
        let backup = try BackupFixture(.mirror)
        for name in ["file", "other"] {
            try backup.write("contents of \(name)", to: name)
            try backup.offload(name)
        }
        return backup
    }

    private func requireKept(
        _ report: RunReport, _ reason: RunReport.KeptReason?, _ backup: BackupFixture, status: Catalog.Run.Status = .complete
    ) throws {
        #expect(report.status == status, "\(String(describing: report.failure)) \(report.omissions)")
        #expect(try !backup.isOffloaded("file"))
        #expect(!backup.cloud.released.contains("file"))
        #expect(report.keptDownloads.first { $0.key.path == path("file") }?.value == reason)
        #expect(try backup.isOffloaded("other"))
        #expect(report.released.files == 1)
    }

    @Test func localFilesAreNeverReleased() async throws {
        let backup = try start()
        for name in ["here", "sub/here"] { try backup.write("local", to: name) }
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(backup.cloud.released.sorted() == ["file", "other"])
        #expect(try !backup.isOffloaded("here") && !backup.isOffloaded("sub/here"))
    }

    @Test func aDownloadThatSomeoneElseWantedStays() async throws {
        let backup = try start()
        backup.cloud.change { $0.wanted = ["file"] }
        try requireKept(await backup.run(), nil, backup)
    }

    @Test func aFileThatCouldNotBePublishedStays() async throws {
        let backup = try start()
        _ = await backup.coordinator(hook: { if case .staged = $0 { throw CancellationError() } }).run()
        // Offloaded again, so that this run starts like the first one.
        for name in ["file", "other"] { try backup.offload(name) }
        let stranger = backup.set.appending(path: "Current/S/file")
        try FileManager.default.createDirectory(at: stranger.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: stranger)
        let report = await backup.run()
        #expect(report.omissions.map(\.reason) == [.nameTaken(by: "file")])
        try requireKept(report, .unfinished, backup, status: .omissions)
    }

    private struct Stop: Error {}

    @Test(arguments: ["journaled", "moved", "settled"]) func nothingIsReleasedBeforeItIsRecorded(_ name: String) async throws {
        let backup = try start()
        let report = await backup.run { if $0.name == name { throw Stop() } }
        #expect(report.status == .failed)
        #expect(backup.cloud.released.isEmpty)
        #expect(report.keptDownloads.values.allSatisfy { $0 == .unfinished } && report.keptDownloads.count == 2)
        #expect(await backup.run().status == .complete)
        try await backup.requireConsistency()
    }

    // MARK: Right after the download

    @Test func aFileIsNotReleasedWhileMacOSIsStillBusyWithIt() async throws {
        let backup = try start()
        backup.cloud.change { $0.lingering = .seconds(600) }
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(backup.cloud.released.isEmpty)
        #expect(report.keptDownloads.count == 2 && report.keptDownloads.values.allSatisfy { $0 == .stillDownloading })
    }

    @Test func aFileHasTimeToSettleBeforeItsRelease() async throws {
        let backup = try start()
        // Nothing tells that the release would come too early.
        backup.cloud.change { ($0.lingering, $0.reportsLingering) = (.milliseconds(300), false) }
        let report = await backup.coordinator(settling: .milliseconds(400)).run()
        #expect(report.status == .complete && report.released.files == 2)
        #expect(try backup.isOffloaded("file") && backup.isOffloaded("other"))
    }

    // MARK: The source

    @Test(arguments: ["contents", "same size and time", "attribute", "permissions", "at the last moment"])
    func aChangedFileStays(_ change: String) async throws {
        let backup = try start(), file = backup.source.appending(path: "file")
        let isLate = change == "at the last moment"
        let report = await backup.run { point in
            switch point {
            case .recorded where !isLate, .releasing(path("S/file")) where isLate: break
            default: return
            }
            switch change {
            case "same size and time":
                var info = stat()
                lstat(file.path, &info)
                let descriptor = open(file.path, O_WRONLY)
                pwrite(descriptor, "C", 1, 0)
                close(descriptor)
                utimensat(AT_FDCWD, file.path, [info.st_mtimespec, info.st_mtimespec], 0)
            case "attribute": setxattr(file.path, "org.glider.test", "v", 1, 0, 0)
            case "permissions": chmod(file.path, 0o600)
            default: try backup.write("edited, and longer than before", to: "file")
            }
        }
        try requireKept(report, .sourceChanged, backup)
    }

    @Test func aNewStatusAloneIsComparedAndReleased() async throws {
        let backup = try start(), file = backup.source.appending(path: "file").path
        let report = await backup.run { if case .recorded(1) = $0 { chflags(file, UInt32(UF_HIDDEN)) } }
        #expect(report.released.files == 2, "\(report.keptDownloads)")
        #expect(try backup.isOffloaded("file"))
    }

    // MARK: iCloud

    @Test func aFileThatIsNotSyncedStays() async throws {
        for (reason, change) in [
            (RunReport.KeptReason.notUploaded, { $0.notUploaded = ["file"] }), (.notUploaded, { $0.conflicting = ["file"] }),
            (.refused("NSCocoaErrorDomain 512, NSFileProviderErrorDomain -2008"), { $0.refusing = ["file"] }),
        ] as [(RunReport.KeptReason, (inout FakeCloud.Behavior) -> Void)] {
            let backup = try start()
            backup.cloud.change(change)
            try requireKept(await backup.run(), reason, backup)
        }
    }

    @Test func aReleaseWithoutEffectIsReported() async throws {
        let backup = try start()
        backup.cloud.change { $0.ignoring = ["file"] }
        let report = await backup.run()
        #expect(report.status == .complete)
        #expect(report.keptDownloads.map(\.value) == [.refused("no effect")])
        #expect(try !backup.isOffloaded("file"))
    }

    /// iCloud often needs a few seconds until it accepts a new state.
    @Test func aRefusedReleaseIsTriedAgain() async throws {
        let backup = try start()
        backup.cloud.change { $0.notUploaded = ["file"] }
        let report = await backup.run { if case .releasing(path("S/file")) = $0 { backup.cloud.change { $0.notUploaded = [] } } }
        #expect(report.released.files == 2)
    }

    // MARK: The destination

    @Test(arguments: [false, true]) func aMissingCopyIsNoReasonToRelease(_ isServer: Bool) async throws {
        let backup = try start(), copy = backup.set.appending(path: "Current/S/file")
        let report = await backup.run(checksCompleted: isServer) { if case .recorded = $0 { try? FileManager.default.removeItem(at: copy) } }
        try requireKept(report, .copyNotConfirmed, backup)
    }

    /// Only a server has to prove that it holds the right contents.
    @Test func aServerThatStoredSomethingElseIsNoticed() async throws {
        let backup = try start(), copy = backup.set.appending(path: "Current/S/file")
        let report = await backup.run(checksCompleted: true) { point in
            guard case .recorded = point else { return }
            var info = stat()
            lstat(copy.path, &info)
            let file = open(copy.path, O_WRONLY)
            pwrite(file, "X", 1, 0)
            close(file)
            utimensat(AT_FDCWD, copy.path, [info.st_mtimespec, info.st_mtimespec], 0)
        }
        try requireKept(report, .copyNotConfirmed, backup)
    }

    @Test func aServerThatHoldsTheCopyIsEnough() async throws {
        let backup = try start()
        #expect(await backup.run(checksCompleted: true).released.files == 2)
    }

    // MARK: Interruptions

    /// Nobody remembers after a crash who has downloaded a file. So what is on this Mac by then stays.
    @Test(arguments: ["staged:1", "journaled:1", "published:1", "settled:1", "recorded:1", "releasing:1"])
    func afterACrashDownloadedFilesStay(_ point: String) async throws {
        let backup = try start()
        try await backup.runUntilKilled(at: point)
        let local = try ["file", "other"].filter { try !backup.isOffloaded($0) }
        #expect(!local.isEmpty)
        let report = await backup.run()
        #expect(report.status == .complete, "\(point): \(String(describing: report.failure))")
        #expect(try backup.current() == ["file": "file contents of file", "other": "file contents of other"])
        for name in local { #expect(try !backup.isOffloaded(name), "\(name) after \(point)") }
        #expect(Set(backup.cloud.released).isDisjoint(with: local))
        try await backup.requireConsistency("\(point)")
    }

    @Test func aPackagePublishedBeforeTheConnectionWasLostIsReleasedAfterwards() async throws {
        let backup = try BackupFixture(.versioned)
        for name in ["Note.rtfd/1", "Note.rtfd/sub/2"] { try backup.write("text of \(name)", to: name) }
        try backup.offload("Note.rtfd")
        let isDone = Mutex(false)
        let report = await backup.coordinator(reconnects: [.milliseconds(10)], hook: { point in
            guard case .recorded = point, !isDone.withLock({ let old = $0; $0 = true; return old }) else { return }
            throw DestinationError.connectionLost
        }).run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(backup.cloud.requested == ["Note.rtfd"] && backup.cloud.released == ["Note.rtfd"])
        #expect(try backup.isOffloaded("Note.rtfd") && report.keptDownloads.isEmpty)
        try await backup.requireConsistency()
    }

    /// The same run still knows what it has downloaded.
    @Test(arguments: ["staged", "journaled", "moved", "recorded", "releasing"])
    func aLostDestinationDoesNotPreventTheRelease(_ name: String) async throws {
        let backup = try start(), isLost = Mutex(false)
        let report = await backup.coordinator(reconnects: [.milliseconds(10)], hook: { point in
            guard point.name == name, !isLost.withLock({ let old = $0; $0 = true; return old }) else { return }
            throw DestinationError.connectionLost
        }).run()
        #expect(report.status == .complete, "\(String(describing: report.failure))")
        #expect(report.released.files == 2 && report.keptDownloads.isEmpty, "\(report.keptDownloads)")
        #expect(backup.cloud.requested.count == 2)
        #expect(try backup.current().count == 2)
        try await backup.requireConsistency()
    }
}
