import Foundation
import Synchronization
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(1))) struct ThrottleTests {
    private func date(_ hour: Int, _ minute: Int = 0) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: hour, minute: minute))!
    }

    private func seconds(_ work: () async throws -> Void) async rethrows -> Double {
        let start = ContinuousClock.now
        try await work()
        return (ContinuousClock.now - start) / .seconds(1)
    }

    // MARK: Limit

    @Test func aLimitCountsOnlyAtItsTimes() {
        let day = SpeedLimit(bytesPerSecond: 5, hours: .init(start: 8 * 60, end: 18 * 60 + 30))
        #expect([7, 8, 18, 19].map { day.rate(at: date($0)) } == [nil, 5, 5, nil])
        #expect(day.rate(at: date(18, 29)) == 5 && day.rate(at: date(18, 30)) == nil)
        let night = SpeedLimit(bytesPerSecond: 5, hours: .init(start: 22 * 60, end: 6 * 60))
        #expect([21, 22, 0, 5, 6].map { night.rate(at: date($0)) } == [nil, 5, 5, 5, nil])
        #expect(SpeedLimit(bytesPerSecond: 5).rate(at: date(3)) == 5)
        #expect(SpeedLimit(bytesPerSecond: 5, hours: .init(start: 60, end: 60)).rate(at: date(12)) == 5)
    }

    @Test func aWrongLimitIsAProblem() throws {
        #expect(!SpeedLimit(bytesPerSecond: 0).isValid && !SpeedLimit(bytesPerSecond: 1, hours: .init(start: 0, end: 1_440)).isValid)
        var preset = try BackupFixture(.mirror).saved
        preset.speedLimit = SpeedLimit(bytesPerSecond: 0)
        #expect(preset.problems == [.invalidSpeedLimit])
        preset.speedLimit = SpeedLimit(bytesPerSecond: 7, hours: .init(start: 480, end: 1_080))
        let file = FileManager.default.temporaryDirectory.appending(path: "\(preset.id).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try PresetStore.write(preset, to: file)
        #expect(try PresetStore.read(file) == preset)
    }

    // MARK: Waiting

    @Test func allThreadsShareTheLimit() async throws {
        let throttle = Throttle(SpeedLimit(bytesPerSecond: 1_000_000)), pool = IOThreadPool(name: "test", threads: 4)
        let time = try await seconds {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { try await pool.run { job in try throttle.pass(50_000, checkpoint: job.checkpoint) } } }
                try await group.waitForAll()
            }
        }
        #expect(time > 0.38 && time < 5 && throttle.takeHasWaited() && !throttle.takeHasWaited())
    }

    @Test func withoutALimitNobodyWaits() async throws {
        let hour = Mutex(3), throttle = Throttle(SpeedLimit(bytesPerSecond: 1, hours: .init(start: 480, end: 1_080)), now: { date(hour.withLock { $0 }) })
        try throttle.pass(1 << 30) { Issue.record("Has waited") }
        #expect(!throttle.takeHasWaited() && throttle.blockSize(atMost: 4 << 20) == 4 << 20)
        hour.withLock { $0 = 12 }
        #expect(throttle.blockSize(atMost: 4 << 20) == 64 << 10)
        // What was moved before is no debt.
        throttle.set(SpeedLimit(bytesPerSecond: 1_000_000))
        let time = try await seconds { try throttle.pass(1_000) {} }
        #expect(time < 1)
        throttle.set(nil)
        try throttle.pass(1 << 30) { Issue.record("Has waited") }
    }

    @Test func aNewLimitCountsForThoseWhoWaitAlready() async throws {
        let throttle = Throttle(SpeedLimit(bytesPerSecond: 1)), pool = IOThreadPool(name: "test", threads: 1), looks = Atomic(0)
        let time = try await seconds {
            try await pool.run { _ in
                try throttle.pass(1_000_000) { if looks.add(1, ordering: .relaxed).newValue == 2 { throttle.set(nil) } }
            }
        }
        #expect(time < 5)
    }

    @Test func aStopEndsTheWait() {
        let throttle = Throttle(SpeedLimit(bytesPerSecond: 1))
        #expect(throws: CancellationError.self) { try throttle.pass(1_000_000) { throw CancellationError() } }
    }

    // MARK: Runs

    @Test func aBackupAndACheckKeepToTheLimit() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write(String(repeating: "a", count: 300_000), to: "a")
        let throttle = Throttle(SpeedLimit(bytesPerSecond: 600_000))
        var start = ContinuousClock.now
        #expect(await backup.coordinator(throttle: throttle).run().status == .complete)
        #expect(ContinuousClock.now - start > .milliseconds(450))
        start = .now
        #expect(await IntegrityCheck(try backup.location(), throttle: throttle).run().intact.files == 1)
        #expect(ContinuousClock.now - start > .milliseconds(450))
    }

    /// Also from the preset alone, as `glider-dev` does it.
    @Test func aStopDoesNotWaitForTheLimit() async throws {
        let backup = try BackupFixture(.versioned)
        #expect(await backup.run().status == .complete)
        try backup.write(String(repeating: "a", count: 3_000_000), to: "a")
        backup.saved.speedLimit = SpeedLimit(bytesPerSecond: 1_000)
        let run = Task { await backup.coordinator().run() }
        try await Task.sleep(for: .milliseconds(700))
        let start = ContinuousClock.now
        run.cancel()
        #expect(await run.value.status == .canceled)
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}
