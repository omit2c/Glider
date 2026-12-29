import Foundation
import Synchronization
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(1))) struct CopyTunerTests {
    /// Pools whose threads all wait, with more work behind them.
    private final class Load: Sendable {
        let pools: CopyTuner.Pools
        private let semaphore = DispatchSemaphore(value: 0)
        private let isOpen = Atomic(false)
        private let tasks = Mutex<[Task<Void, any Error>]>([])

        init(_ tuner: CopyTuner) {
            let counts = tuner.counts
            pools = .init(
                small: .init(name: "small", threads: counts.small), large: .init(name: "large", threads: counts.large),
                moves: .init(name: "moves", threads: counts.small))
        }

        func fill(_ pool: IOThreadPool, _ count: Int = 40) async throws {
            let new = (0..<count).map { _ in
                Task { try await pool.run { [self] _ in if !isOpen.load(ordering: .relaxed) { semaphore.wait() } } }
            }
            tasks.withLock { $0 += new }
            for _ in 0..<2_000 where pool.status.running + pool.status.waiting < count { try await Task.sleep(for: .milliseconds(5)) }
        }

        func end() async throws {
            isOpen.store(true, ordering: .relaxed)
            for _ in 0..<200 { semaphore.signal() }
            for task in tasks.withLock({ $0 }) { try await task.value }
        }
    }

    private func work(_ tuner: CopyTuner, _ load: Load, seconds: Int, isHeldBack: Bool = false, checking: Bool = false) {
        for _ in 0..<seconds {
            for _ in 0..<tuner.counts.small * 2 { tuner.small.finishedFile() }
            if checking { tuner.small.didSomethingElse() }
            tuner.look(at: load.pools, seconds: 1, isHeldBack: isHeldBack)
        }
    }

    @Test func thePoolsFollowTheController() async throws {
        let tuner = CopyTuner(ConcurrencyLimits()), load = Load(tuner)
        try await load.fill(load.pools.small)
        #expect(tuner.counts == (8, 1))
        work(tuner, load, seconds: 35)
        #expect(tuner.counts == (10, 1))
        #expect(load.pools.small.status.threads == 10)
        #expect(load.pools.moves.status.threads == 10)
        try await load.end()
    }

    @Test func timeThatSaysNothingIsLeftOut() async throws {
        let tuner = CopyTuner(ConcurrencyLimits()), load = Load(tuner)
        // Fewer files than threads.
        try await load.fill(load.pools.small, 5)
        work(tuner, load, seconds: 100)
        try await load.fill(load.pools.small)
        work(tuner, load, seconds: 100, isHeldBack: true)
        work(tuner, load, seconds: 100, checking: true)
        #expect(tuner.counts == (8, 1))
        work(tuner, load, seconds: 35)
        #expect(tuner.counts == (10, 1))
        try await load.end()
    }

    @Test func aNumberFromTheUserStays() async throws {
        let tuner = CopyTuner(ConcurrencyLimits(smallCopies: 3)), load = Load(tuner)
        try await load.fill(load.pools.small)
        work(tuner, load, seconds: 200)
        tuner.connectionFailed()
        #expect(tuner.counts == (3, 1))
        try await load.end()
        #expect(CopyTuner(ConcurrencyLimits(smallCopies: 1_000, largeCopies: 5)).counts == (32, 5))
    }

    @Test func theProgressNamesTheCurrentNumbers() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("text", to: "file")
        backup.saved.concurrency.largeCopies = 2
        let coordinator = backup.coordinator()
        _ = await coordinator.run()
        for await progress in coordinator.progress { #expect(progress.smallCopies == 8 && progress.largeCopies == 2) }
    }
}
