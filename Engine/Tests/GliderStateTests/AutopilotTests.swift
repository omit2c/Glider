import Foundation
@testable import GliderEngine
import Synchronization
import Testing
@testable import GliderState

/// A server that can go away, on top of the real folder of the fixture.
private final class FakeServer: DestinationAccess {
    struct State { var isMounted = true, isReachable = true, hasLogin = true, connects = 0, logins = 0, free: Int64 = 1_000, total: Int64 = 2_000 }
    let state = Mutex(State())

    func set(_ change: @Sendable (inout State) -> Void) { state.withLock { change(&$0) } }
    var connects: Int { state.withLock { $0.connects } }

    func isThere(_ preset: Preset) async -> Bool { state.withLock { $0.isMounted } }

    func connect(_ preset: Preset, asksForLogin: Bool) async throws -> FolderReference? {
        try state.withLock {
            if $0.isMounted { return }
            $0.connects += 1
            guard $0.isReachable else { throw ShareError.unreachable(status: EHOSTUNREACH) }
            if asksForLogin { $0.hasLogin = true }
            guard $0.hasLogin else { throw ShareError.loginNeeded }
            $0.isMounted = true
        }
        return nil
    }

    func space(_ preset: Preset) async -> VolumeSpace? { state.withLock { .init(free: $0.free, total: $0.total) } }
}

/// An app with one preset that was backed up once, and a clock that the test moves.
@MainActor private final class PilotFixture {
    let files: AppFixture
    let server = FakeServer()
    let app: AppModel
    let model: PresetModel
    var system = SystemState()
    var offset: TimeInterval = 0
    var notices: [Autopilot.Notice] = []
    private(set) var pilot: Autopilot!

    init(startsNow: Bool = true, _ configure: (inout Automation) -> Void) async throws {
        files = try AppFixture()
        try files.write("one", to: "a.txt")
        app = AppModel(folder: files.root.appending(path: "support"), destinations: server)
        await app.load()
        var preset = try files.draft().result(besides: [])
        preset.destinationShare = ShareAddress(URL(string: "smb://server.local/backup")!)
        model = try app.save(preset)
        app.startBackup(model)
        await files.wait(model)
        #expect(model.status == .complete)
        var automation = Automation()
        configure(&automation)
        app.setAutomation(automation, of: model)
        pilot = Autopilot(app, state: { [unowned self] in system }, notify: { [unowned self] in notices.append($1) }, now: { [unowned self] in .now + offset }, usesTimer: false)
        if startsNow { await start() }
    }

    var runs: Int { model.runs.count }

    func start() async {
        pilot.start()
        await pilot.settle()
    }

    /// Time passes and the timer fires.
    func wait(minutes: Double) async {
        offset += minutes * 60
        pilot.evaluate()
        await pilot.settle()
    }

    func happens(_ event: SystemEvent) async {
        pilot.handle(event)
        await pilot.settle()
    }
}

@Suite(.timeLimit(.minutes(2))) @MainActor struct AutopilotTests {
    private func hourly(_ automation: inout Automation) { automation.schedule = .every(minutes: 60) }

    @Test func aScheduleStartsBackups() async throws {
        let fixture = try await PilotFixture(hourly)
        #expect(fixture.runs == 1 && fixture.model.nextStart != nil)
        await fixture.wait(minutes: 59)
        #expect(fixture.runs == 1)
        await fixture.wait(minutes: 2)
        #expect(fixture.runs == 2 && fixture.model.waiting == nil)
        // Counts from there, although several hours were missed.
        await fixture.wait(minutes: 1)
        #expect(fixture.runs == 2)
        await fixture.wait(minutes: 600)
        await fixture.wait(minutes: 1)
        #expect(fixture.runs == 3 && fixture.notices.isEmpty)
    }

    @Test func nothingStartsBeforeTheFirstBackupOfTheUser() async throws {
        let fixture = try await PilotFixture(hourly)
        let other = try fixture.app.duplicate(fixture.model, name: "Copy")
        #expect(other.preset.automation?.schedule == .every(minutes: 60))
        await fixture.wait(minutes: 61)
        #expect(fixture.runs == 2 && other.status == .neverRun && other.nextStart == nil)
    }

    @Test func damagedCopiesAreWorthANotice() async throws {
        let fixture = try await PilotFixture(hourly), model = fixture.model
        let catalogs = fixture.files.root.appending(path: "support/Catalogs")
        let copy = fixture.files.destination.appending(path: model.preset.destinationSubfolder! + "/Current/Documents/a.txt")
        try Data("two".utf8).write(to: copy)
        try JSONEncoder().encode(CheckRecord(now: .now - 40 * 86_400))
            .write(to: catalogs.appending(path: "\(model.preset.backupSetID!.uuidString).sqlite.checked"))
        await fixture.wait(minutes: 61)
        #expect(fixture.runs == 2 && fixture.notices == [.damaged])
        await fixture.wait(minutes: 61)
        #expect(fixture.runs == 3 && fixture.notices == [.damaged])
    }

    @Test func nothingStartsAfterTheEnd() async throws {
        let fixture = try await PilotFixture(hourly)
        fixture.pilot.stop()
        await fixture.wait(minutes: 61)
        await fixture.happens(.woke)
        #expect(fixture.runs == 1)
    }

    @Test func aStartAtLaunch() async throws {
        let fixture = try await PilotFixture { $0.startsAtLaunch = true }
        #expect(fixture.runs == 2)
        await fixture.happens(.woke)
        #expect(fixture.runs == 2)
    }

    @Test func aBackupWaitsForPower() async throws {
        let fixture = try await PilotFixture { hourly(&$0); $0.needsMainsPower = true }
        fixture.system.hasMainsPower = false
        await fixture.wait(minutes: 61)
        #expect(fixture.runs == 1 && fixture.model.waiting == .mainsPower)
        #expect(await fixture.pilot.unmetCondition(of: fixture.model) == .mainsPower)
        fixture.system.hasMainsPower = true
        await fixture.happens(.powerChanged)
        #expect(fixture.runs == 2 && fixture.model.waiting == nil)
    }

    @Test func onlyAllowedNetworksCount() async throws {
        let fixture = try await PilotFixture { hourly(&$0); $0.wifiNetworks = ["Home"] }
        func waiting() async -> Autopilot.Waiting? { await fixture.pilot.unmetCondition(of: fixture.model) }
        fixture.system.wifiName = "Café"
        #expect(await waiting() == .network)
        fixture.system.wifiName = nil
        #expect(await waiting() == .network)
        fixture.system.mayReadWiFiName = false
        #expect(await waiting() == .wifiPermission)
        fixture.system.isWired = true
        #expect(await waiting() == nil)
        fixture.app.change(fixture.model) { $0.automation?.allowsWired = false }
        #expect(await waiting() == .wifiPermission)
        fixture.system.wifiName = "Home"
        #expect(await waiting() == nil)
    }

    @Test func theDestinationNeedsEnoughSpace() async throws {
        let fixture = try await PilotFixture { hourly(&$0); $0.minimumFreeSpace = 2_000 }
        await fixture.wait(minutes: 61)
        #expect(fixture.runs == 1 && fixture.model.waiting == .space(free: 1_000, needed: 2_000))
        // Also for a backup that the user starts.
        fixture.app.startBackup(fixture.model)
        await fixture.pilot.settle()
        #expect(fixture.model.failure as? RunFailure == .notEnoughSpace(needed: 2_000, free: 1_000))
        fixture.server.set { $0.free = 3_000 }
        await fixture.wait(minutes: 61)
        #expect(fixture.model.status == .complete)
    }

    @Test func aServerIsConnectedWhenNeeded() async throws {
        let fixture = try await PilotFixture(hourly)
        fixture.server.set { $0.isMounted = false }
        await fixture.happens(.networkChanged)
        #expect(fixture.server.connects == 0)
        await fixture.wait(minutes: 61)
        #expect(fixture.server.connects == 1 && fixture.runs == 2)
    }

    @Test func anUnreachableServerIsTriedLessAndLessOften() async throws {
        let fixture = try await PilotFixture(hourly)
        fixture.server.set { $0.isMounted = false; $0.isReachable = false }
        await fixture.wait(minutes: 61)
        #expect(fixture.model.waiting == .destination && fixture.server.connects == 1 && fixture.model.status == .complete)
        await fixture.wait(minutes: 0.5)
        #expect(fixture.server.connects == 1)
        await fixture.wait(minutes: 0.6)
        #expect(fixture.server.connects == 2)
        await fixture.wait(minutes: 1.5)
        #expect(fixture.server.connects == 2)
        await fixture.wait(minutes: 0.6)
        #expect(fixture.server.connects == 3)
        // A new network is worth another try at once.
        fixture.server.set { $0.isReachable = true }
        await fixture.happens(.networkChanged)
        #expect(fixture.runs == 2 && fixture.model.waiting == nil && fixture.notices.isEmpty)
    }

    @Test func aMissingLoginIsNotTriedAgain() async throws {
        let fixture = try await PilotFixture(hourly)
        fixture.server.set { $0.isMounted = false; $0.hasLogin = false }
        await fixture.wait(minutes: 61)
        #expect(fixture.model.waiting == .login && fixture.notices == [.login])
        await fixture.wait(minutes: 600)
        await fixture.happens(.networkChanged)
        #expect(fixture.server.connects == 1 && fixture.runs == 1 && fixture.notices == [.login])
        try await fixture.pilot.connect(fixture.model)
        await fixture.pilot.settle()
        #expect(fixture.runs == 2 && fixture.model.waiting == nil)
    }

    @Test func aDestinationThatComesBackStartsABackup() async throws {
        let fixture = try await PilotFixture { $0.startsOnConnect = true }
        #expect(fixture.runs == 1)   // it was there all the time
        fixture.offset = 3600
        fixture.server.set { $0.isMounted = false; $0.isReachable = false }
        await fixture.happens(.networkChanged)
        #expect(fixture.runs == 1 && fixture.model.waiting == nil)
        fixture.server.set { $0.isReachable = true }
        await fixture.happens(.networkChanged)
        #expect(fixture.runs == 2)
        // Not again if the connection only comes and goes.
        fixture.offset = 0
        fixture.server.set { $0.isMounted = false; $0.isReachable = false }
        await fixture.happens(.volumesChanged)
        fixture.server.set { $0.isReachable = true }
        await fixture.happens(.volumesChanged)
        #expect(fixture.runs == 2)
    }

    @Test func aFailureIsToldOnce() async throws {
        let fixture = try await PilotFixture(hourly)
        // The set is gone although its folder is there.
        try FileManager.default.removeItem(at: fixture.files.destination.appending(path: "Glider Backups"))
        await fixture.wait(minutes: 61)
        #expect(fixture.model.status == .failed && fixture.notices == [.failed])
        await fixture.wait(minutes: 61)
        #expect(fixture.notices == [.failed])
    }

    @Test func aFullDestinationIsToldOnceForAllItsPresets() async throws {
        let fixture = try await PilotFixture(hourly), app = fixture.app
        let other = try app.duplicate(fixture.model, name: "Copy")
        app.setAutomation(Automation(), of: other)
        fixture.server.set { $0.free = 90 }
        await fixture.wait(minutes: 61)
        #expect(fixture.model.spaceWarning == .almostFull && fixture.model.status == .complete && fixture.notices == [.space])
        app.startBackup(other)
        await fixture.files.wait(other)
        #expect(other.spaceWarning == .almostFull && fixture.notices == [.space])
        // Somebody has made room, and it did not last.
        for free in [1_000, 90] as [Int64] {
            fixture.server.set { $0.free = free }
            await fixture.wait(minutes: 61)
        }
        #expect(fixture.notices == [.space, .space])
    }

    @Test func aBackupCanBeRequested() async throws {
        let fixture = try await PilotFixture { $0.needsMainsPower = true }
        #expect(try await fixture.pilot.requestBackup(of: fixture.model.id))
        #expect(try await fixture.pilot.requestBackup(of: fixture.model.id) == false)
        await fixture.pilot.settle()
        #expect(fixture.runs == 2 && fixture.notices.isEmpty)

        fixture.system.hasMainsPower = false
        await #expect(throws: Autopilot.Refusal.condition(.mainsPower)) { try await fixture.pilot.requestBackup(of: fixture.model.id) }
        let other = try fixture.app.duplicate(fixture.model, name: "Copy")
        await #expect(throws: Autopilot.Refusal.neverBackedUp) { try await fixture.pilot.requestBackup(of: other.id) }
        fixture.app.change(other) { $0.sources = [] }
        await #expect(throws: Autopilot.Refusal.noFolders) { try await fixture.pilot.requestBackup(of: other.id) }
        await #expect(throws: Autopilot.Refusal.removed) { try await fixture.pilot.requestBackup(of: UUID()) }
        #expect(fixture.runs == 2)
    }

    /// Nobody looks at the window, and without a schedule nothing would try again.
    @Test func aRequestedBackupThatFailsIsTold() async throws {
        let fixture = try await PilotFixture { _ in }
        fixture.server.set { ($0.isMounted, $0.hasLogin) = (false, false) }
        #expect(try await fixture.pilot.requestBackup(of: fixture.model.id))
        await fixture.pilot.settle()
        #expect(fixture.notices == [.login] && fixture.server.state.withLock { $0.logins } == 0)
    }

    @Test func aRequestWaitsUntilThePresetsAreThere() async throws {
        let fixture = try await PilotFixture { _ in }
        let again = AppModel(folder: fixture.files.root.appending(path: "support"), destinations: fixture.server)
        let pilot = Autopilot(again, state: { .init() }, notify: { _, _ in }, usesTimer: false), id = fixture.model.id
        async let answer = pilot.requestBackup(of: id)
        await Task.yield()
        await again.load()
        #expect(try await answer)
        await again.idle()
        #expect(again.presets[0].runs.count == 2)
    }

    @Test func aDecisionIsAskedFor() async throws {
        let fixture = try await PilotFixture(hourly)
        try fixture.files.remove("a.txt")
        await fixture.wait(minutes: 61)
        #expect(fixture.model.holds.map(\.reason) == [.emptySource] && fixture.notices == [.decision])
    }

    @Test func aLongAbsenceIsTold() async throws {
        let fixture = try await PilotFixture(hourly)
        fixture.server.set { $0.isMounted = false; $0.isReachable = false }
        await fixture.wait(minutes: 61)
        #expect(fixture.notices.isEmpty)
        await fixture.wait(minutes: 11 * 24 * 60)
        await fixture.wait(minutes: 61)
        #expect(fixture.notices == [.overdue])
    }

    @Test func aJobKeepsTheMacAwakeOnlyWhileItWorks() async throws {
        let job = Job(.backup, sleep: SleepPolicy()) { _ in }
        #expect(!job.keepsAwake)
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        let running = Task { await job.run(AsyncStream { _ in }, { [] }) { for await _ in stream { break } } }
        while !job.keepsAwake { await Task.yield() }
        job.pause()
        #expect(!job.keepsAwake)
        job.resume()
        #expect(job.keepsAwake)
        var progress = RunProgress()
        progress.phase = .waitingForDestination
        job.update(progress)
        #expect(!job.keepsAwake)
        continuation.finish()
        await running.value
        #expect(!job.keepsAwake)
    }

    @Test func theUserDecidesWhetherAJobKeepsTheMacAwake() async throws {
        let sleep = SleepPolicy()
        sleep.mode = .never
        let job = Job(.backup, sleep: sleep) { _ in }
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        let running = Task { await job.run(AsyncStream { _ in }, { [] }) { for await _ in stream { break } } }
        while !job.isProtected { await Task.yield() }
        #expect(!job.keepsAwake)

        // A change counts right away, and without mains power only one of the modes gives in.
        sleep.mode = .mainsPower
        #expect(job.keepsAwake)
        sleep.hasMainsPower = false
        #expect(!job.keepsAwake && job.isProtected)
        sleep.mode = .always
        #expect(job.keepsAwake)
        sleep.mode = .mainsPower
        #expect(!job.keepsAwake)
        sleep.hasMainsPower = true
        #expect(job.keepsAwake)

        // Not for a job that has nothing to do.
        job.pause()
        sleep.mode = .always
        #expect(!job.keepsAwake && !job.isProtected)
        job.resume()
        #expect(job.keepsAwake)
        var progress = RunProgress()
        progress.phase = .waitingForDestination
        job.update(progress)
        sleep.mode = .mainsPower
        #expect(!job.keepsAwake && !job.isProtected)
        progress.phase = .copying
        job.update(progress)
        #expect(job.keepsAwake)
        continuation.finish()
        await running.value
        sleep.mode = .always
        #expect(!job.keepsAwake && !job.isProtected)
    }

    /// Whatever a server address contains, and wherever Glider writes.
    @Test func noPasswordIsEverWritten() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        var preset = try fixture.draft().result(besides: [])
        preset.destinationShare = ShareAddress(URL(string: "smb://me:MARKER-SECRET@server.local/backup")!)
        let model = try fixture.app.save(preset)
        await fixture.backUp(model)
        #expect(model.status == .complete)
        let files = try #require(FileManager.default.enumerator(at: fixture.root, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        var seen = 0
        for file in files {
            guard let data = try? Data(contentsOf: file) else { continue }
            seen += 1
            #expect(data.range(of: Data("MARKER-SECRET".utf8)) == nil, "\(file.path)")
            #expect(data.range(of: Data("me:".utf8 + Data("MARKER".utf8))) == nil)
        }
        #expect(seen > 5)
    }
}
