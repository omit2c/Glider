import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// A OneDrive whose app is closed. Requests get lost then, and nothing can be released.
@Suite(.timeLimit(.minutes(1))) struct CloudAppTests {
    // MARK: When to open it, and when to give up

    private struct Clock {
        var watch = CloudAppWatch(.init())
        var now = ContinuousClock.now

        mutating func look(_ isRunning: Bool, after seconds: Int = 0) -> CloudAppWatch.Change {
            now += .seconds(seconds)
            return watch.look(isRunning: isRunning, at: now)
        }
    }

    @Test func aClosedAppIsOpenedAFewTimesAndGivenUpInTheEnd() {
        var clock = Clock()
        #expect(clock.look(true) == .init() && clock.watch.state == .here)
        #expect(clock.look(false) == .init(isGone: true, opens: true) && clock.watch.state == .closed && clock.watch.noticed != nil)
        #expect(clock.look(false, after: 59) == .init())
        #expect(clock.look(false, after: 1) == .init(opens: true))
        #expect(clock.look(false, after: 240) == .init(opens: true))
        #expect(clock.look(false, after: 899) == .init() && clock.watch.state == .closed)
        #expect(clock.look(false, after: 1) == .init() && clock.watch.state == .givenUp)
        // Still worth it if it comes back later.
        #expect(clock.look(true) == .init() && clock.look(true, after: 5) == .init(isBack: true))
        #expect(clock.watch.state == .here && clock.watch.returns == 1 && clock.watch.noticed == nil)
    }

    @Test func anAppThatHasJustStartedGetsAMoment() {
        var clock = Clock()
        _ = clock.look(false)
        #expect(clock.look(true, after: 1) == .init() && clock.watch.state == .closed)
        #expect(clock.look(true, after: 4) == .init())
        // It has quit again, so the moment starts over.
        _ = clock.look(false, after: 1)
        #expect(clock.look(true, after: 1) == .init() && clock.look(true, after: 4) == .init())
        #expect(clock.look(true, after: 1) == .init(isBack: true))
    }

    @Test func anAppThatKeepsQuittingIsNotOpenedForever() {
        var clock = Clock()
        func quit(_ clock: inout Clock) -> CloudAppWatch.Change {
            let change = clock.look(false, after: 10)
            _ = clock.look(true, after: 1)
            _ = clock.look(true, after: 5)
            return change
        }
        for _ in 1...5 { #expect(quit(&clock).opens) }
        #expect(!clock.look(false, after: 10).opens && clock.watch.state == .givenUp)
        _ = clock.look(true, after: 1)
        _ = clock.look(true, after: 5)
        // Something was delivered in between, so it is worth it again.
        clock.watch.arrived()
        #expect(quit(&clock).opens)
    }

    // MARK: Whole backups

    private let names = (0..<12).map { "\($0)" }

    private func start(isAppRunning: Bool, canOpenApp: Bool = true) throws -> BackupFixture {
        let backup = try BackupFixture(.mirror, folder: "Library/CloudStorage/OneDrive-Personal")
        for name in names {
            try backup.write("contents of \(name)", to: name)
            try backup.offload(name)
        }
        try backup.write("here", to: "local")
        backup.cloud.change { ($0.isAppRunning, $0.canOpenApp) = (isAppRunning, canOpenApp) }
        return backup
    }

    /// Calls `body` as soon as the backup says that it waits for the app.
    private func onClosed(_ coordinator: RunCoordinator, _ body: @escaping @Sendable () -> Void) -> Task<CloudService?, Never> {
        Task {
            var service: CloudService?
            for await progress in coordinator.progress {
                guard service == nil, let closed = progress.closedApp else { continue }
                service = closed.service
                body()
            }
            return service
        }
    }

    /// The user closes OneDrive while files are on their way and opens it later. Nothing would arrive by itself.
    @Test func whatWasAskedForIsAskedForAgainOnceTheAppIsBack() async throws {
        let backup = try start(isAppRunning: true, canOpenApp: false), isClosed = Mutex(false)
        backup.cloud.change { $0.stalled = Set(names) }
        var apps = BackupFixture.apps
        apps.waiting = .seconds(30)
        let coordinator = backup.coordinator(apps: apps, hook: { point in
            guard case .downloading = point, !isClosed.withLock({ let old = $0; $0 = true; return old }) else { return }
            backup.cloud.change { ($0.isAppRunning, $0.stalled) = (false, []) }
        })
        let closed = onClosed(coordinator) { backup.cloud.change { $0.isAppRunning = true } }
        let start = ContinuousClock.now, report = await coordinator.run()
        // Without noticing that the app was away, it would take 30 seconds until somebody asks again.
        #expect(.now - start < .seconds(20))
        #expect(await closed.value == .oneDrive)
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(report.released.files == 12 && report.keptDownloads.isEmpty, "\(report.keptDownloads)")
        // Only those that were on their way.
        #expect((13...16).contains(backup.cloud.requested.count))
        #expect(try backup.current().count == 13)
    }

    @Test func gliderOpensTheApp() async throws {
        let backup = try start(isAppRunning: false), coordinator = backup.coordinator()
        let report = await coordinator.run()
        #expect(report.status == .complete && report.released.files == 12, "\(report.omissions) \(report.keptDownloads)")
        #expect(backup.cloud.openings == 1)
        // Nobody has asked before.
        #expect(backup.cloud.requested.count == 12)
        let steps = coordinator.takeActivity().map(\.step)
        #expect(steps.contains(.appClosed(.oneDrive)) && steps.contains(.openingApp(.oneDrive)) && steps.contains(.appIsBack(.oneDrive)))
    }

    @Test func anAppThatStaysAwayEndsTheWait() async throws {
        let backup = try start(isAppRunning: false, canOpenApp: false)
        let report = await backup.run()
        #expect(report.status == .omissions && backup.cloud.openings >= 2)
        #expect(report.omissions.count == 12 && report.omissions.allSatisfy { $0.reason == .appClosed })
        #expect(backup.cloud.requested.isEmpty)
        #expect(try backup.current() == ["local": "file here"])

        backup.cloud.change { $0.isAppRunning = true }
        let next = await backup.run()
        #expect(next.status == .complete && next.released.files == 12)
    }

    @Test func aReleaseWaitsForTheAppAndIsLeftToTheNextRun() async throws {
        let backup = try start(isAppRunning: true, canOpenApp: false)
        let report = await backup.run { if case .recorded = $0 { backup.cloud.change { $0.isAppRunning = false } } }
        #expect(report.status == .complete && report.copied.files == 13)
        #expect(report.keptDownloads.count == 12 && report.keptDownloads.values.allSatisfy { $0 == .appClosed }, "\(report.keptDownloads)")

        backup.cloud.change { $0.isAppRunning = true }
        let next = await backup.run()
        #expect(next.released.files == 12 && next.downloaded.files == 0)
    }

    @Test func nobodyOpensAnAppThatIsNotNeeded() async throws {
        let backup = try start(isAppRunning: false)
        backup.saved.cloudMode = .localOnly
        #expect(await backup.run().omissions.allSatisfy { $0.reason == .onlineOnly })
        #expect(backup.cloud.openings == 0)

        backup.saved.cloudMode = .saveSpace
        for name in names { try backup.cloud.deliver(backup.source.appending(path: name)) }
        #expect(await backup.run().status == .complete)
        #expect(backup.cloud.openings == 0)
    }

    @Test func aStopDuringTheWaitTakesNoTime() async throws {
        let backup = try start(isAppRunning: false, canOpenApp: false)
        var apps = BackupFixture.apps
        apps.waiting = .seconds(600)
        let coordinator = backup.coordinator(apps: apps), running = Task { await coordinator.run() }
        let closed = onClosed(coordinator) { running.cancel() }
        #expect(await running.value.status == .canceled)
        #expect(await closed.value == .oneDrive)
    }
}
