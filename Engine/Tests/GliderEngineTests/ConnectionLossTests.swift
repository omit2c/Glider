import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// Takes the destination away at different moments. The volumes are small disk images that are detached
/// by force, which is the closest a test gets to a server that is gone.
@Suite(.timeLimit(.minutes(3))) struct ConnectionLossTests {
    /// Long enough on a busy Mac, because attaching an image can take seconds.
    private static let patiently = Array(repeating: Duration.milliseconds(100), count: 1_200)

    private struct Setup {
        let place: BackupFixture
        let image: DiskImage
        let backup: BackupFixture
        let before: [String: String]
    }

    /// One finished run, and then changes of every kind.
    private func start(_ strategy: Strategy = .versioned) async throws -> Setup {
        let place = try BackupFixture(strategy)
        let image = try DiskImage(in: place.root)
        let backup = try BackupFixture(strategy, destination: image.mount)
        for index in 0..<12 { try backup.write("old \(index)", to: "\(index)") }
        for name in ["gone/a", "gone/b", "becomes folder", "same"] { try backup.write("old \(name)", to: name) }
        #expect(await backup.run().status == .complete)
        let before = try backup.contents(of: backup.source)
        for index in 0..<12 { try backup.write("new, \(index)", to: "\(index)") }
        for name in ["gone", "becomes folder"] { try backup.remove(name) }
        try backup.write("inside", to: "becomes folder/file")
        return Setup(place: place, image: image, backup: backup, before: before)
    }

    private func requireEverything(_ setup: Setup, _ comment: Comment? = nil) async throws {
        let backup = setup.backup
        #expect(try backup.current() == backup.contents(of: backup.source), comment)
        #expect(try await backup.state(of: 1) == setup.before, comment)
        try await backup.requireConsistency(comment)
        #expect(await backup.run().copied.count == 0, comment)
    }

    /// Calls `body` when a run gets to a point for the given time, such as `published:2`.
    private func at(_ point: String, _ body: @escaping @Sendable () throws -> Void) -> @Sendable (RunPoint) throws -> Void {
        let parts = point.split(separator: ":"), passed = Mutex(0)
        return { current in
            guard current.name == parts[0], passed.withLock({ $0 += 1; return $0 }) == Int(parts[1])! else { return }
            try body()
        }
    }

    /// Calls `body` each time the coordinator starts to wait, and returns how often that was.
    private func whenWaiting(_ coordinator: RunCoordinator, _ body: @escaping @Sendable () async throws -> Void) -> Task<Int, any Error> {
        Task {
            var count = 0, isWaiting = false
            for await progress in coordinator.progress {
                if progress.phase == .waitingForDestination, !isWaiting {
                    try await body()
                    count += 1
                }
                isWaiting = progress.phase == .waitingForDestination
            }
            return count
        }
    }

    /// Long enough for several looks at the destination.
    private func letItLook() async throws { try await Task.sleep(for: .seconds(1)) }

    // MARK: It comes back

    @Test(arguments: [
        "reading:3", "staged:2", "journaling:2", "journaled:1", "journaled:2", "cleared:2", "archived:2", "published:3", "moved:1", "settled:1", "recorded:1",
        "recorded:2",
    ])
    func theRunContinuesAfterALoss(at point: String) async throws {
        let setup = try await start()
        let coordinator = setup.backup.coordinator(
            batchSize: 6, reconnects: Self.patiently, hook: at(point) { try setup.image.detach() })
        let waited = whenWaiting(coordinator) { try setup.image.attach() }
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(point): \(String(describing: report.failure)) \(report.omissions)")
        #expect(try await waited.value == 1, "\(point)")
        // Half as many workers from now on.
        #expect(coordinator.tuner.counts == (4, 1))
        try await requireEverything(setup, "\(point)")
    }

    /// Nobody else brings the share back, and it comes back in another place.
    @Test func theRunConnectsTheDestinationItself() async throws {
        let setup = try await start()
        let side = setup.place.root.appending(path: "side")
        try FileManager.default.createDirectory(at: side, withIntermediateDirectories: true)
        let tries = Mutex(0)
        let coordinator = setup.backup.coordinator(batchSize: 6, reconnects: Self.patiently, connect: { _ in
            guard tries.withLock({ $0 += 1; return $0 }) == 2 else { return nil }
            try? setup.image.attach(at: side)
            return try? FolderReference(to: side)
        }, hook: at("published:3") { try setup.image.detach() })
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(String(describing: report.failure)) \(report.omissions)")
        #expect(tries.withLock { $0 } == 2)
        try setup.image.detach()
        try setup.image.attach()
        try await requireEverything(setup)
    }

    @Test(arguments: [60, 100_000]) func aLineOfTheJournalThatArrivedOnlyInPartIsForgotten(_ missing: Int) async throws {
        let setup = try await start()
        let coordinator = setup.backup.coordinator(
            batchSize: 6, reconnects: Self.patiently, hook: at("journaled:2") { try setup.image.detach() })
        let waited = whenWaiting(coordinator) {
            let side = setup.place.root.appending(path: "side")
            try FileManager.default.createDirectory(at: side, withIntermediateDirectories: true)
            try setup.image.attach(at: side)
            let folder = side.appending(path: "Glider Backups/Test/.glider/journal")
            let file = try folder.appending(path: #require(FileManager.default.contentsOfDirectory(atPath: folder.path).first))
            let data = try Data(contentsOf: file)
            let last = try #require(data.dropLast().lastIndex(of: UInt8(ascii: "\n"))) + 1
            // Never more than the last line, because the ones before it had been confirmed.
            try data.prefix(max(data.count - missing, last)).write(to: file)
            try setup.image.detach()
            try setup.image.attach()
        }
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(String(describing: report.failure)) \(report.omissions)")
        #expect(try await waited.value == 1)
        try await requireEverything(setup)
    }

    @Test(arguments: [
        ("published:3", "recovering:2"), ("archived:2", "recovered:1"), ("journaled:2", "recovering:1"), ("moved:1", "reading:20"),
    ])
    func theConnectionCanBreakAgainDuringTheRecovery(_ first: String, _ second: String) async throws {
        let setup = try await start()
        let losses = Mutex(0)
        let loss: @Sendable () throws -> Void = {
            losses.withLock { $0 += 1 }
            try setup.image.detach()
        }
        let one = at(first, loss), two = at(second, loss)
        let coordinator = setup.backup.coordinator(batchSize: 6, reconnects: Self.patiently, hook: { point in
            try one(point)
            try two(point)
        })
        // The second time may follow so soon that the progress never shows anything in between.
        let attaching = Task {
            for await progress in coordinator.progress where progress.phase == .waitingForDestination { try setup.image.attach() }
        }
        let report = await coordinator.run()
        try await attaching.value
        #expect(report.status == .complete, "\(first), \(second): \(String(describing: report.failure)) \(report.omissions)")
        #expect(losses.withLock { $0 } == 2, "\(first), \(second)")
        try await requireEverything(setup, "\(first), \(second)")
    }

    /// Here, the run that needs the recovery ended with a crash, so nothing but its recovery is under way.
    @Test(arguments: ["recovering:1", "recovering:3", "recovered:1"])
    func theRecoveryOfAnEarlierRunWaitsToo(_ point: String) async throws {
        let setup = try await start()
        try await setup.backup.runUntilKilled(at: "archived:3")
        let coordinator = setup.backup.coordinator(reconnects: Self.patiently, hook: at(point) { try setup.image.detach() })
        let waited = whenWaiting(coordinator) { try setup.image.attach() }
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(point): \(String(describing: report.failure))")
        #expect(report.recovered == 2)
        #expect(try await waited.value == 1, "\(point)")
        // Nothing was copied when it broke off, so the number of workers is not to blame.
        #expect(coordinator.tuner.counts == (8, 1))
        try await requireEverything(setup, "\(point)")
    }

    @Test func aFirstRunContinuesToo() async throws {
        let place = try BackupFixture(.mirror)
        let image = try DiskImage(in: place.root)
        let backup = try BackupFixture(.mirror, destination: image.mount)
        for index in 0..<10 { try backup.write("\(index)", to: "folder/\(index)") }
        let coordinator = backup.coordinator(reconnects: Self.patiently, hook: at("published:2") { try image.detach() })
        let waited = whenWaiting(coordinator) { try image.attach() }
        #expect(await coordinator.run().status == .complete)
        #expect(try await waited.value == 1)
        #expect(try backup.current() == backup.contents(of: backup.source))
        try await backup.requireConsistency()
    }

    /// The run is complete by then, and only the copy of its catalog is missing.
    @Test(arguments: ["uploadingCatalog:1", "catalogUploaded:1", "catalogSwitched:1"])
    func theCatalogIsUploadedAfterALoss(at point: String) async throws {
        let setup = try await start()
        let coordinator = setup.backup.coordinator(reconnects: Self.patiently, hook: at(point) { try setup.image.detach() })
        let waited = whenWaiting(coordinator) { try setup.image.attach() }
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(point): \(String(describing: report.failure))")
        #expect(report.catalogExportFailure == nil, "\(point)")
        #expect(try await waited.value == 1, "\(point)")
        try setup.backup.loseCatalog()
        _ = try await setup.backup.importCatalog()
        #expect(try await setup.backup.state(of: 1) == setup.before, "\(point)")
        #expect(try await setup.backup.state(of: #require(report.run)) == setup.backup.contents(of: setup.backup.source), "\(point)")
        try await requireEverything(setup, "\(point)")
    }

    @Test func stoppingEndsTheWaitForTheCatalogButNotTheBackup() async throws {
        let setup = try await start()
        let coordinator = setup.backup.coordinator(
            reconnects: Self.patiently, hook: at("catalogUploaded:1") { try setup.image.detach() })
        let run = Task { await coordinator.run() }
        for await progress in coordinator.progress where progress.phase == .waitingForDestination { run.cancel() }
        let report = await run.value
        #expect(report.status == .complete)
        #expect(report.catalogExportFailure as? DestinationError == .connectionLost)
        try setup.image.attach()
        #expect(await setup.backup.run().catalogExportFailure == nil)
        try await requireEverything(setup)
    }

    @Test func aLossAfterTheEndLeavesOnlyLittleToTidyUp() async throws {
        let setup = try await start()
        let report = await setup.backup.run(hook: at("finished:1") { try setup.image.detach() })
        #expect(report.status == .complete)
        #expect(await setup.backup.run().status == .failed)
        try setup.image.attach()
        #expect(await setup.backup.run().status == .complete)
        try await requireEverything(setup)
    }

    // MARK: Something else is there

    @Test func anotherVolumeAtTheSamePathIsLeftAlone() async throws {
        let setup = try await start()
        let other = try DiskImage(in: setup.place.root, inPlaceOf: setup.image)
        let coordinator = setup.backup.coordinator(
            batchSize: 6, reconnects: Self.patiently, hook: at("published:4") { try setup.image.detach() })
        let waited = whenWaiting(coordinator) {
            try other.attach()
            try await letItLook()
            #expect(try FileManager.default.contentsOfDirectory(atPath: other.mount.path).filter { !$0.hasPrefix(".") }.isEmpty)
            try other.detach()
            try setup.image.attach()
        }
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(String(describing: report.failure))")
        #expect(try await waited.value == 1)
        try await requireEverything(setup)
    }

    /// Two servers can have a share of the same name, and then only the identifier tells them apart.
    private func exchangeSet(_ setup: Setup, withStranger isStranger: Bool) throws -> UUID {
        let id = UUID(), files = FileManager.default
        let side = setup.place.root.appending(path: "side")
        try files.createDirectory(at: side, withIntermediateDirectories: true)
        try setup.image.attach(at: side)
        let sets = side.appending(path: "Glider Backups")
        try files.moveItem(at: sets.appending(path: "Test"), to: sets.appending(path: "Mine"))
        if isStranger {
            for name in [".glider/staging", "Current", "Versions", "Deleted"] {
                try files.createDirectory(at: sets.appending(path: "Test/\(name)"), withIntermediateDirectories: true)
            }
            try JSONEncoder().encode(BackupSet(format: 1, id: id)).write(to: sets.appending(path: "Test/.glider/backup-set.json"))
        }
        try setup.image.detach()
        try setup.image.attach()
        return id
    }

    private func bringBackSet(_ setup: Setup, _ strange: [String: String]) throws {
        let side = setup.place.root.appending(path: "side"), sets = side.appending(path: "Glider Backups")
        try setup.image.detach()
        try setup.image.attach(at: side)
        let found = sets.appending(path: "Test")
        if FileManager.default.fileExists(atPath: found.path) {
            #expect(try setup.backup.contents(of: found) == strange)
            try FileManager.default.removeItem(at: found)
        }
        try FileManager.default.moveItem(at: sets.appending(path: "Mine"), to: found)
        try setup.image.detach()
        try setup.image.attach()
    }

    @Test(arguments: [true, false]) func anotherBackupSetAtTheSamePathIsLeftAlone(_ isStranger: Bool) async throws {
        let setup = try await start()
        let coordinator = setup.backup.coordinator(
            batchSize: 6, reconnects: Self.patiently, hook: at("published:4") { try setup.image.detach() })
        let waited = whenWaiting(coordinator) {
            _ = try exchangeSet(setup, withStranger: isStranger)
            let strange = isStranger ? try setup.backup.contents(of: setup.backup.set) : [:]
            try await letItLook()
            try bringBackSet(setup, strange)
        }
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(String(describing: report.failure))")
        #expect(try await waited.value == 1)
        try await requireEverything(setup)
    }

    @Test func aStrangerWhoStaysIsNamedInTheReport() async throws {
        let setup = try await start()
        let id = Mutex<UUID?>(nil)
        let coordinator = setup.backup.coordinator(batchSize: 6, reconnects: [.milliseconds(10)], hook: at("published:4") {
            try setup.image.detach()
            let new = try exchangeSet(setup, withStranger: true)
            id.withLock { $0 = new }
        })
        let report = await coordinator.run()
        #expect(report.status == .failed)
        #expect(report.failure as? DestinationError == .otherBackupSet(try #require(id.withLock { $0 })))
        try bringBackSet(setup, setup.backup.contents(of: setup.backup.set))
        #expect(await setup.backup.run().status == .complete)
        try await requireEverything(setup)
    }

    // MARK: It stays away

    @Test(arguments: ["staged:2", "journaled:2", "published:3", "recorded:1"])
    func aDestinationThatStaysAwayFailsTheRun(_ point: String) async throws {
        let setup = try await start()
        let coordinator = setup.backup.coordinator(
            batchSize: 6, reconnects: Array(repeating: .milliseconds(20), count: 3), hook: at(point) { try setup.image.detach() })
        let report = await coordinator.run()
        #expect(report.status == .failed)
        #expect(report.failure as? DestinationError == .connectionLost, "\(String(describing: report.failure))")
        // Nothing appears in its place.
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.image.mount.path).isEmpty)
        #expect(await setup.backup.run().status == .failed)

        try setup.image.attach()
        #expect(await setup.backup.run().status == .complete, "\(point)")
        try await requireEverything(setup, "\(point)")
    }

    /// In the moment a volume goes away, macOS can answer with any code. What is left at its place is only the
    /// empty mount point, and that must not look like another drive.
    @Test func aVagueErrorIsStillALostConnection() async throws {
        let setup = try await start()
        let coordinator = setup.backup.coordinator(batchSize: 6, reconnects: [.milliseconds(20)], hook: at("staged:2") {
            try setup.image.detach()
            throw DestinationError.failed(nil, errno: EIO)
        })
        let report = await coordinator.run()
        #expect(report.status == .failed)
        #expect(report.failure as? DestinationError == .connectionLost, "\(String(describing: report.failure))")
    }

    @Test func aRecoveryWhoseDestinationStaysAwayIsRepeatedLater() async throws {
        let setup = try await start()
        try await setup.backup.runUntilKilled(at: "archived:3")
        let report = await setup.backup.coordinator(
            reconnects: [.milliseconds(20)], hook: at("recovering:2") { try setup.image.detach() }).run()
        #expect(report.status == .failed && report.failure as? DestinationError == .connectionLost)
        #expect(try await setup.backup.catalog().latestRun()?.status == .running)
        try setup.image.attach()
        #expect(await setup.backup.run().status == .complete)
        try await requireEverything(setup)
    }

    // MARK: Stopping

    @Test(arguments: ["staged:2", "published:3", "recorded:1"]) func aRunThatWaitsCanBeStopped(_ point: String) async throws {
        let setup = try await start()
        let coordinator = setup.backup.coordinator(
            batchSize: 6, reconnects: [.seconds(3_600)], hook: at(point) { try setup.image.detach() })
        let run = Mutex<Task<RunReport, Never>?>(nil)
        let waited = whenWaiting(coordinator) { run.withLock { $0 }?.cancel() }
        let task = Task { await coordinator.run() }
        run.withLock { $0 = task }
        let report = await task.value
        #expect(report.status == .canceled, "\(point): \(String(describing: report.failure))")
        #expect(try await waited.value == 1)

        try setup.image.attach()
        #expect(await setup.backup.run().status == .complete, "\(point)")
        try await requireEverything(setup, "\(point)")
    }

    @Test func aRecoveryThatWaitsCanBeStopped() async throws {
        let setup = try await start()
        try await setup.backup.runUntilKilled(at: "archived:3")
        let coordinator = setup.backup.coordinator(reconnects: [.seconds(3_600)], hook: at("recovering:2") { try setup.image.detach() })
        let run = Mutex<Task<RunReport, Never>?>(nil)
        let waited = whenWaiting(coordinator) { run.withLock { $0 }?.cancel() }
        let task = Task { await coordinator.run() }
        run.withLock { $0 = task }
        #expect(await task.value.status == .canceled)
        #expect(try await waited.value == 1)
        try setup.image.attach()
        #expect(await setup.backup.run().status == .complete)
        try await requireEverything(setup)
    }

    /// The destination does not answer, but nobody has noticed yet. Publishing what is ready would hang, too.
    @Test func stoppingDoesNotWaitForADestinationThatHangs() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["a", "b"] { try backup.write(name, to: name) }
        let go = DispatchSemaphore(value: 0), run = Mutex<Task<RunReport, Never>?>(nil)
        let batches = Mutex(0), staged = Mutex(0), done = Mutex(0)
        defer { go.signal() }
        let coordinator = backup.coordinator(hook: { point in
            switch point {
            case .staged:
                guard staged.withLock({ $0 += 1; return $0 }) == 2 else { return }
                // The other file has to be ready, or there would be nothing to publish.
                while done.withLock({ $0 }) == 0 { usleep(1_000) }
                run.withLock { $0 }?.cancel()
                go.wait()
            case .journaling: batches.withLock { $0 += 1 }
            default: break
            }
        })
        let reading = Task { for await progress in coordinator.progress { done.withLock { $0 = progress.filesDone } } }
        defer { reading.cancel() }
        run.withLock { $0 = Task { await coordinator.run() } }
        let task = try #require(run.withLock { $0 })
        #expect(await task.value.status == .canceled)
        #expect(batches.withLock { $0 } == 0)
    }

    /// A move that never returns must not hold up a stop. The next run finds out what became of it.
    @Test(arguments: [false, true]) func stoppingDoesNotWaitForAMoveThatHangs(_ isPaused: Bool) async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("old", to: "a")
        #expect(await backup.run().status == .complete)
        try backup.write("new, a", to: "a")
        let go = DispatchSemaphore(value: 0), isHanging = Mutex(false)
        let coordinator = backup.coordinator(stopLimit: .milliseconds(300), hook: { point in
            guard case .archived(path("S/a")) = point, !isHanging.withLock({ $0 }) else { return }
            isHanging.withLock { $0 = true }
            go.wait()
        })
        let run = Task { await coordinator.run() }
        while !isHanging.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        // A pause publishes what is ready, so it waits for the same move.
        let pause = isPaused ? Task { await coordinator.pause() } : nil
        if isPaused { try await Task.sleep(for: .milliseconds(50)) }
        let start = ContinuousClock.now
        run.cancel()
        let report = await run.value
        await pause?.value
        #expect(ContinuousClock.now - start < .seconds(20))
        #expect(report.status == .canceled, "\(String(describing: report.failure))")

        go.signal()
        var next = await backup.run()
        for _ in 0..<200 where next.failure as? RunFailure == .alreadyRunning {
            try await Task.sleep(for: .milliseconds(20))
            next = await backup.run()
        }
        #expect(next.status == .complete, "\(String(describing: next.failure))")
        #expect(try backup.current() == ["a": "file new, a"])
        #expect(try await backup.state(of: 1) == ["a": "file old"])
        try await backup.requireConsistency()
    }
}
