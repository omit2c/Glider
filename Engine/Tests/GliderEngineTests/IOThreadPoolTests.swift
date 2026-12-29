import Foundation
import Synchronization
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(1))) struct IOThreadPoolTests {
    /// Blocks threads the way a dead network share does, until the test opens it.
    private final class Gate: Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        func wait() { semaphore.wait() }
        func open(_ count: Int = 1) { for _ in 0..<count { semaphore.signal() } }
    }

    private struct Failure: Error {}

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }

    @Test func returnsResultsAndErrorsFromItsOwnThreads() async throws {
        let pool = IOThreadPool(name: "test", threads: 2)
        let name = try await pool.run { _ in Thread.current.name }
        #expect(name == "test")
        await #expect(throws: Failure.self) { try await pool.run { _ in throw Failure() } }
    }

    @Test func neverRunsMoreCallsThanThreadsAndCanBeResized() async throws {
        let pool = IOThreadPool(name: "test", threads: 2)
        let gate = Gate()
        let tasks = (0..<6).map { _ in Task { try await pool.run { _ in gate.wait() } } }
        try await eventually { pool.status.waiting == 4 }
        #expect(pool.status == .init(threads: 2, running: 2, waiting: 4, hung: 0))

        pool.resize(to: 5)
        try await eventually { pool.status.running == 5 }
        #expect(pool.status.waiting == 1)

        pool.resize(to: 1)
        gate.open(5)
        try await eventually { pool.status == .init(threads: 1, running: 1, waiting: 0, hung: 0) }
        gate.open()
        for task in tasks { try await task.value }
    }

    @Test func everyThreadHasItsOwnNumberAndNumbersAreUsedAgain() async throws {
        let pool = IOThreadPool(name: "test", threads: 3)
        for _ in 0..<3 {
            let gate = Gate(), workers = Mutex<Set<Int>>([])
            let tasks = (0..<3).map { _ in
                Task { try await pool.run { job in
                    _ = workers.withLock { $0.insert(job.worker) }
                    gate.wait()
                } }
            }
            try await eventually { pool.status.running == 3 && workers.withLock { $0.count } == 3 }
            #expect(workers.withLock { $0 } == [1, 2, 3])
            gate.open(3)
            for task in tasks { try await task.value }
            pool.resize(to: 1)
            try await eventually { pool.status.threads == 1 }
            try await Task.sleep(for: .milliseconds(20))   // until the surplus threads have ended
            pool.resize(to: 3)
        }
    }

    @Test func canceledWaitingWorkNeverRuns() async throws {
        let pool = IOThreadPool(name: "test", threads: 1)
        let gate = Gate()
        let blocker = Task { try await pool.run { _ in gate.wait() } }
        try await eventually { pool.status.running == 1 }
        let ran = Atomic(false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await pool.run { _ in ran.store(true, ordering: .relaxed) } }
            try await eventually { pool.status.waiting == 1 }
            group.cancelAll()
            await #expect(throws: CancellationError.self) { try await group.next() }
        }
        #expect(pool.status.waiting == 0)
        gate.open()
        try await blocker.value
        let hasRun = ran.load(ordering: .relaxed)
        #expect(!hasRun)
    }

    @Test func runningWorkSeesTheCancellationAtItsNextCheckpoint() async throws {
        let pool = IOThreadPool(name: "test", threads: 1)
        let task = Task {
            try await pool.run { job in
                while true {
                    try job.checkpoint()
                    usleep(1_000)
                }
            }
        }
        try await eventually { pool.status.running == 1 }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(pool.status.hung == 0)
    }

    @Test func hungCallIsAbandonedAndItsThreadReplaced() async throws {
        let setups = Atomic(0)
        let pool = IOThreadPool(name: "test", threads: 1) { setups.add(1, ordering: .relaxed) }
        let gate = Gate()
        let lateCheckpoint = Atomic(false)
        await #expect(throws: IOThreadPoolError.stalled) {
            try await pool.run(stallLimit: .milliseconds(50)) { job in
                gate.wait()
                do { try job.checkpoint() } catch { lateCheckpoint.store(true, ordering: .relaxed) }
            }
        }
        #expect(pool.status == .init(threads: 1, running: 0, waiting: 0, hung: 1))
        #expect(try await pool.run { _ in 7 } == 7)
        let started = setups.load(ordering: .relaxed)
        #expect(started == 2)

        // Once the call returns, its thread ends and the work is told to stop.
        gate.open()
        try await eventually { pool.status == .init(threads: 1, running: 0, waiting: 0, hung: 0) }
        let wasStopped = lateCheckpoint.load(ordering: .relaxed)
        #expect(wasStopped)
    }

    @Test func checkpointsKeepLongWorkAlive() async throws {
        let pool = IOThreadPool(name: "test", threads: 1)
        let done = try await pool.run(stallLimit: .milliseconds(400)) { job in
            for _ in 0..<40 {
                try job.checkpoint()
                usleep(20_000)
            }
            return true
        }
        #expect(done)
    }

    @Test func cancelingAHungCallGivesControlBack() async throws {
        let pool = IOThreadPool(name: "test", threads: 1, cancelGrace: .milliseconds(50))
        let gate = Gate()
        let task = Task { try await pool.run { _ in gate.wait() } }
        try await eventually { pool.status.running == 1 }
        task.cancel()
        // Not a CancellationError: the call may still take effect.
        await #expect(throws: IOThreadPoolError.stalled) { try await task.value }
        #expect(pool.status.hung == 1)
        gate.open()
        try await eventually { pool.status.hung == 0 }
    }

    @Test func refusesWorkWhenTooManyCallsHang() async throws {
        let pool = IOThreadPool(name: "test", threads: 1, maximumHung: 2)
        let gate = Gate()
        for _ in 0..<2 {
            await #expect(throws: IOThreadPoolError.stalled) {
                try await pool.run(stallLimit: .milliseconds(20)) { _ in gate.wait() }
            }
        }
        await #expect(throws: IOThreadPoolError.tooManyHungCalls) { try await pool.run { _ in } }
        gate.open(2)
        try await eventually { pool.status.hung == 0 }
        try await pool.run { _ in }
    }

    // MARK: Hurry

    @Test func inAHurryHungCallsAreAbandonedSooner() async throws {
        let pool = IOThreadPool(name: "test", threads: 2), gate = Gate()
        let hung = Task { try await pool.run(stallLimit: .seconds(600)) { _ in gate.wait() } }
        let alive = Task {
            try await pool.run(stallLimit: .seconds(600)) { job in
                for _ in 0..<40 {
                    try job.checkpoint()
                    usleep(20_000)
                }
                return true
            }
        }
        try await eventually { pool.status.running == 2 }
        pool.hurry(.milliseconds(400))
        await #expect(throws: IOThreadPoolError.stalled) { try await hung.value }
        #expect(try await alive.value)
        // Also for what starts later, and for work without a limit of its own.
        await #expect(throws: IOThreadPoolError.stalled) { try await pool.run { _ in gate.wait() } }
        gate.open(2)
        try await eventually { pool.status.hung == 0 }
    }

    // MARK: Threads that cannot be started

    /// Starts only as many threads as it is allowed to.
    private final class Limit: Sendable {
        private let left: Mutex<Int>
        init(_ count: Int) { left = Mutex(count) }
        func allow(_ count: Int) { left.withLock { $0 = count } }
        func start(_ name: String, _ body: @escaping @Sendable () -> Void) -> Bool {
            guard left.withLock({ if $0 > 0 { $0 -= 1; return true } else { return false } }) else { return false }
            return IOThreadPool.startThread(name, body)
        }
    }

    @Test func workDoesNotWaitForThreadsThatCannotBeStarted() async throws {
        let limit = Limit(0), pool = IOThreadPool(name: "test", threads: 2, start: limit.start)
        #expect(pool.status.threads == 0)
        await #expect(throws: IOThreadPoolError.noThreads) { try await pool.run { _ in } }
        // As soon as there are threads again, the pool works.
        limit.allow(1)
        #expect(try await pool.run { $0.worker } == 1)
        #expect(pool.status.threads == 1)
        limit.allow(1)
        try await pool.run { _ in }
        #expect(pool.status.threads == 2)
    }

    @Test func waitingWorkFailsIfAHungThreadCannotBeReplaced() async throws {
        let limit = Limit(1), pool = IOThreadPool(name: "test", threads: 1, start: limit.start), gate = Gate()
        let hung = Task { try await pool.run(stallLimit: .milliseconds(200)) { _ in gate.wait() } }
        try await eventually { pool.status.running == 1 }
        let waiting = Task { try await pool.run { _ in } }
        await #expect(throws: IOThreadPoolError.stalled) { try await hung.value }
        await #expect(throws: IOThreadPoolError.noThreads) { try await waiting.value }
        gate.open()
        try await eventually { pool.status.hung == 0 }
    }

    @Test func threadsEndWithThePool() async throws {
        weak var marker: Marker?
        do {
            let object = Marker()
            marker = object
            let pool = IOThreadPool(name: "test", threads: 3) { [object] in _ = object }
            try await pool.run { _ in }
        }
        try await eventually { marker == nil }
    }

    private final class Marker: Sendable {}
}
