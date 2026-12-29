import Synchronization

/// Counts what the threads of one pool have done since the last look.
final class WorkCounter: Sendable {
    private let files = Atomic(0), bytes = Atomic<Int64>(0), others = Atomic(0)

    func finishedFile() { files.add(1, ordering: .relaxed) }
    func wrote(_ count: Int) { bytes.add(Int64(count), ordering: .relaxed) }
    /// Work that keeps a thread busy but says nothing about the destination.
    func didSomethingElse() { others.add(1, ordering: .relaxed) }

    fileprivate func take() -> (files: Int, bytes: Int64, isOnlyCopying: Bool) {
        (files.exchange(0, ordering: .relaxed), bytes.exchange(0, ordering: .relaxed), others.exchange(0, ordering: .relaxed) == 0)
    }
}

/// Adjusts the number of threads while a run copies. It lives as long as the run, so a lost connection
/// still counts after the reconnect.
///
/// A number set by the user stays as it is, whatever happens.
final class CopyTuner: Sendable {
    struct Pools: Sendable {
        let small, large: IOThreadPool
        /// Has as many threads as `small`. Every small file is copied by one pool and moved by the other.
        let moves: IOThreadPool
    }

    let small = WorkCounter(), large = WorkCounter()
    private let state: Mutex<State>

    private struct State {
        var small, large: ConcurrencyController
    }

    init(_ limits: ConcurrencyLimits) {
        func controller(_ limit: Int?, _ automatic: (start: Int, maximum: Int)) -> ConcurrencyController {
            guard let limit else { return .init(range: 1...automatic.maximum, start: automatic.start) }
            let fixed = min(max(limit, 1), 32)
            return .init(range: fixed...fixed, start: fixed)
        }
        state = Mutex(State(
            small: controller(limits.smallCopies, ConcurrencyLimits.small), large: controller(limits.largeCopies, ConcurrencyLimits.large)))
    }

    var counts: (small: Int, large: Int) { state.withLock { ($0.small.count, $0.large.count) } }

    func connectionFailed() {
        state.withLock {
            $0.small.connectionFailed()
            $0.large.connectionFailed()
        }
    }

    /// Looks at the pools once a second until the task is canceled.
    func run(_ pools: Pools, _ gate: PauseGate, _ throttle: Throttle, _ meter: ProgressMeter) async {
        _ = (small.take(), large.take())
        // Stands still while the Mac sleeps.
        let clock = SuspendingClock()
        var last = clock.now
        while (try? await Task.sleep(for: .seconds(1))) != nil {
            let now = clock.now
            look(at: pools, seconds: (now - last) / .seconds(1), isHeldBack: gate.isPaused || throttle.takeHasWaited())
            last = now
            report(to: meter)
        }
    }

    func report(to meter: ProgressMeter) {
        let counts = counts
        meter.change { ($0.smallCopies, $0.largeCopies) = (counts.small, counts.large) }
    }

    /// `isHeldBack` if the user has paused the run or limited its speed, so that it tells nothing about the destination.
    func look(at pools: Pools, seconds: Double, isHeldBack: Bool) {
        func sample(_ work: WorkCounter, _ pool: IOThreadPool, _ count: Int) -> ConcurrencyController.Sample {
            let done = work.take(), status = pool.status
            // Surplus threads still finish a file after the number was reduced.
            let isBusy = status.threads == count && status.running + status.waiting >= count
            return .init(
                seconds: seconds, files: done.files, bytes: done.bytes, isSteady: isBusy && done.isOnlyCopying && !isHeldBack)
        }
        state.withLock { state in
            state.small.add(sample(small, pools.small, state.small.count))
            state.large.add(sample(large, pools.large, state.large.count))
            pools.small.resize(to: state.small.count)
            pools.moves.resize(to: state.small.count)
            pools.large.resize(to: state.large.count)
        }
    }
}
