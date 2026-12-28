import Foundation
import Synchronization

public enum IOThreadPoolError: Error {
    /// The call gave no sign of life for too long and was abandoned. It may still take effect later.
    case stalled
    case tooManyHungCalls
}

/// Runs blocking calls on threads of its own, so a dead network share never blocks Swift's threads.
///
/// A blocked system call cannot be interrupted. When one hangs, the pool gives up on it instead: the
/// caller gets `stalled`, a new thread takes over, and the old one ends whenever its call returns.
/// Until then it counts as hung. The abandoned work may still finish its current call, so the caller
/// must treat the outcome as unknown and look at the destination again.
public final class IOThreadPool: Sendable {
    public struct Status: Hashable, Sendable {
        /// Threads that take work, without the hung ones.
        public var threads: Int
        public var running: Int
        public var waiting: Int
        /// Abandoned calls that have not returned yet.
        public var hung: Int
    }

    // Threads keep the core alive, not the pool, so they can end when the pool goes away.
    private let core: IOThreadPoolCore

    /// `setup` runs once at the start of every thread, also of those that replace a hung one.
    /// `cancelGrace` is how long canceled work may take to reach a checkpoint before it is abandoned.
    public init(
        name: String, threads: Int, cancelGrace: Duration = .seconds(5), maximumHung: Int = 64,
        setup: (@Sendable () -> Void)? = nil
    ) {
        core = IOThreadPoolCore(name: name, cancelGrace: cancelGrace, maximumHung: maximumHung, setup: setup)
        resize(to: threads)
    }

    deinit { core.close() }

    public var status: Status { core.status }

    /// Takes effect at once for new threads. Surplus threads finish their current work first.
    public func resize(to threads: Int) {
        precondition(threads > 0, "Waiting work would never run")
        core.resize(to: threads)
    }

    /// Runs `work` on one of the threads and waits for it.
    ///
    /// Canceled work that still waits never runs. Work that runs learns of it at its next checkpoint.
    /// `stallLimit` is the longest time between two checkpoints. Without it, only cancellation ends
    /// the wait for a hung call.
    public func run<Value: Sendable>(
        stallLimit: Duration? = nil, _ work: @escaping @Sendable (IOJob) throws -> Value
    ) async throws -> Value {
        let job = IOJob(stallLimit: stallLimit)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                job.fail = { continuation.resume(throwing: $0) }
                job.perform = { [core] job in
                    let result = Result { try work(job) }
                    guard core.finish(job) else { return false }
                    continuation.resume(with: result)
                    return true
                }
                core.submit(job)
            }
        } onCancel: {
            core.cancel(job)
        }
    }
}

/// One piece of work, as seen from inside.
public final class IOJob: @unchecked Sendable {
    /// Number of the thread that runs this work. No two threads have the same number at the same time,
    /// and a hung one keeps its number until it ends.
    public fileprivate(set) var worker = 0
    fileprivate let stallLimit: UInt64?
    fileprivate let isCanceled = Atomic(false)
    fileprivate let lastSign = Atomic<UInt64>(0)
    // Set once before the job is submitted.
    fileprivate var fail: (any Error) -> Void = { _ in }
    fileprivate var perform: (IOJob) -> Bool = { _ in false }

    fileprivate init(stallLimit: Duration?) { self.stallLimit = stallLimit?.nanoseconds }

    /// Call this between blocks of work. It proves that the work still moves and throws if nobody
    /// waits for the result any more.
    public func checkpoint() throws {
        if isCanceled.load(ordering: .relaxed) { throw CancellationError() }
        lastSign.store(Self.now, ordering: .relaxed)
    }

    /// Stands still while the Mac sleeps. Otherwise every call would look hung after waking up.
    fileprivate static var now: UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
}

/// Whoever takes a job out of `waiting` or `running` resumes its caller, so that happens exactly once.
private final class IOThreadPoolCore: @unchecked Sendable {
    private let name: String
    private let cancelGrace: UInt64
    private let maximumHung: Int
    private let setup: (@Sendable () -> Void)?

    // Guards everything below.
    private let condition = NSCondition()
    private var target = 0
    private var threads = 0
    private var workers: Set<Int> = []
    private var hung = 0
    private var waiting: [IOJob] = []
    private var running: [ObjectIdentifier: IOJob] = [:]
    private var isWatching = false

    init(name: String, cancelGrace: Duration, maximumHung: Int, setup: (@Sendable () -> Void)?) {
        self.name = name
        self.cancelGrace = cancelGrace.nanoseconds
        self.maximumHung = maximumHung
        self.setup = setup
    }

    var status: IOThreadPool.Status {
        condition.withLock { .init(threads: threads, running: running.count, waiting: waiting.count, hung: hung) }
    }

    func resize(to count: Int) {
        condition.withLock {
            target = count
            startMissingThreads()
            condition.broadcast()
        }
    }

    func close() {
        condition.withLock {
            target = 0
            condition.broadcast()
        }
    }

    func submit(_ job: IOJob) {
        let refusal: (any Error)? = condition.withLock {
            if job.isCanceled.load(ordering: .relaxed) { return CancellationError() }
            if hung >= maximumHung { return IOThreadPoolError.tooManyHungCalls }
            waiting.append(job)
            condition.signal()
            return nil
        }
        if let refusal { job.fail(refusal) }
    }

    func cancel(_ job: IOJob) {
        let wasWaiting = condition.withLock {
            // Restarts the clock, so the grace period counts from here.
            if !job.isCanceled.exchange(true, ordering: .relaxed) { job.lastSign.store(IOJob.now, ordering: .relaxed) }
            guard let index = waiting.firstIndex(where: { $0 === job }) else {
                startWatching()
                return false
            }
            waiting.remove(at: index)
            return true
        }
        if wasWaiting { job.fail(CancellationError()) }
    }

    /// Returns false if the job was abandoned. Its thread has been replaced and must end.
    func finish(_ job: IOJob) -> Bool {
        condition.withLock {
            if running.removeValue(forKey: ObjectIdentifier(job)) != nil { return true }
            hung -= 1
            return false
        }
    }

    // MARK: Threads

    /// Needs the lock.
    private func startMissingThreads() {
        while threads < target {
            threads += 1
            // The lowest free number, so that resizing does not lead to ever new ones.
            let worker = (1...).first { !workers.contains($0) }!
            workers.insert(worker)
            let thread = Thread { [self] in
                setup?()
                while let job = next(for: worker), job.perform(job) {}
                _ = condition.withLock { workers.remove(worker) }
            }
            thread.name = name
            thread.qualityOfService = .utility
            thread.start()
        }
    }

    private func next(for worker: Int) -> IOJob? {
        condition.withLock {
            while true {
                if threads > target {
                    threads -= 1
                    // This thread may have used up a signal that was meant for waiting work.
                    condition.signal()
                    return nil
                }
                if !waiting.isEmpty {
                    let job = waiting.removeFirst()
                    job.lastSign.store(IOJob.now, ordering: .relaxed)
                    job.worker = worker
                    running[ObjectIdentifier(job)] = job
                    if job.stallLimit != nil { startWatching() }
                    return job
                }
                condition.wait()
            }
        }
    }

    // MARK: Hung calls

    /// Needs the lock.
    private func startWatching() {
        guard !isWatching else { return }
        isWatching = true
        Task { [self] in
            while let pause = abandonStalled() { try? await Task.sleep(nanoseconds: pause) }
        }
    }

    /// Returns when to look again, or nothing if no running job has a limit.
    private func abandonStalled() -> UInt64? {
        var failed: [(IOJob, IOThreadPoolError)] = []
        let pause: UInt64? = condition.withLock {
            let now = IOJob.now
            var nextLook: UInt64?
            for (id, job) in running {
                let isCanceled = job.isCanceled.load(ordering: .relaxed)
                guard let limit = isCanceled ? min(cancelGrace, job.stallLimit ?? .max) : job.stallLimit else { continue }
                let last = job.lastSign.load(ordering: .relaxed)
                let quiet = now > last ? now - last : 0
                if quiet < limit {
                    nextLook = min(nextLook ?? .max, limit - quiet)
                    continue
                }
                job.isCanceled.store(true, ordering: .relaxed)
                running[id] = nil
                threads -= 1
                hung += 1
                failed.append((job, .stalled))
            }
            startMissingThreads()
            if hung >= maximumHung {
                failed += waiting.map { ($0, .tooManyHungCalls) }
                waiting = []
            }
            isWatching = nextLook != nil
            // Looks again soon in any case, because a job with a shorter limit may have started.
            return nextLook.map { min(max($0, 1_000_000), 250_000_000) }
        }
        for (job, error) in failed { job.fail(error) }
        return pause
    }
}

private extension Duration {
    var nanoseconds: UInt64 { UInt64(max(self / .nanoseconds(1), 0)) }
}
