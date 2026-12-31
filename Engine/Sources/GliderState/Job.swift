import Foundation
import GliderEngine
import Observation

/// Something long that works for one preset right now.
@MainActor @Observable public final class Job: Identifiable {
    public enum Kind: Hashable, Sendable { case backup, cleanup, check, restore, catalogImport }

    public nonisolated let id = UUID()
    public let kind: Kind
    public let startedAt = Date.now
    public private(set) var progress = RunProgress()
    /// Files per second and the time that is left. Empty until there is enough to go by.
    public private(set) var estimate = Estimate()
    /// Every step since the beginning.
    public let log = ActivityLog()
    public private(set) var isStopping = false
    public private(set) var isPaused = false
    public var canPause: Bool { pauseWork != nil && !isStopping }

    @ObservationIgnored private var isWorking = false
    private var pauseWork: (@Sendable (Bool) async -> Void)?
    @ObservationIgnored private var stopWork: (@Sendable () -> Void)?
    @ObservationIgnored var phaseChanged: (() -> Void)?
    /// Tells macOS that there is work to do, so that it does not slow down or end Glider.
    @ObservationIgnored private var activity: (token: any NSObjectProtocol, keepsAwake: Bool)?
    @ObservationIgnored private let sleep: SleepPolicy
    var isProtected: Bool { activity != nil }
    /// An idle Mac does not fall asleep.
    var keepsAwake: Bool { activity?.keepsAwake == true }

    /// `pause` gets true to pause and false to go on.
    init(_ kind: Kind, sleep: SleepPolicy, pause: (@Sendable (Bool) async -> Void)? = nil) {
        self.kind = kind
        self.sleep = sleep
        pauseWork = pause
    }

    func update(_ progress: RunProgress, at now: ContinuousClock.Instant = .now) {
        let isNewPhase = self.progress.phase != progress.phase
        self.progress = progress
        estimate.add(progress, at: now)
        if isNewPhase {
            stayAwake()
            phaseChanged?()
        }
    }

    /// Runs the work in a task that `stop` can cancel, and shows its progress meanwhile.
    func run<Value: Sendable>(
        _ progress: AsyncStream<RunProgress>, _ activity: @escaping @Sendable () -> [Activity], _ work: @escaping @Sendable () async -> Value
    ) async -> Value {
        let task = Task { await work() }
        stopWork = { task.cancel() }
        if isStopping { task.cancel() }
        isWorking = true
        stayAwake()
        let watcher = Task {
            for await value in progress {
                update(value)
                log.add(activity())
            }
        }
        let value = await task.value
        watcher.cancel()
        log.add(activity())
        stopWork = nil
        isWorking = false
        stayAwake()
        return value
    }

    /// For the next part of the same job. Without this, a pause would still go to the part that is over.
    func setPause(_ work: (@Sendable (Bool) async -> Void)?) {
        pauseWork = work
        guard isPaused else { return }
        if let work { Task { await work(true) } } else {
            isPaused = false
            stayAwake()
        }
    }

    public func pause() { setPaused(true) }
    public func resume() { setPaused(false) }

    private func setPaused(_ value: Bool) {
        guard let pauseWork, isPaused != value, !isStopping else { return }
        isPaused = value
        stayAwake()
        Task { await pauseWork(value) }
    }

    /// Not while paused or without a destination, which could take hours. Waiting for space ends by itself, and without this
    /// a first backup of photos would not get on at night.
    func stayAwake() {
        let isNeeded = isWorking && !isPaused && progress.phase != .waitingForDestination
        let wanted = isNeeded ? sleep.keepsAwake : nil
        guard wanted != activity?.keepsAwake else { return }
        let old = activity
        activity = wanted.map { keepsAwake in
            (ProcessInfo.processInfo.beginActivity(
                options: keepsAwake ? .userInitiated : .userInitiatedAllowingIdleSystemSleep, reason: "Glider is copying files"), keepsAwake)
        }
        // After the new one has begun, so that there is no gap.
        if let old { ProcessInfo.processInfo.endActivity(old.token) }
        if isNeeded { sleep.add(self) } else { sleep.remove(self) }
    }

    /// Ends the job in a controlled way, which can take a moment.
    public func stop() {
        isStopping = true
        stopWork?()
    }

    /// What holds up the job, if it is something the user can understand and maybe change.
    public enum Bottleneck: Hashable, Sendable { case paused, destination, space, iCloud, download }

    public var bottleneck: Bottleneck? {
        if isPaused { return .paused }
        if progress.phase == .waitingForDestination { return .destination }
        if progress.phase == .waitingForSpace { return .space }
        if progress.phase == .waitingForICloud { return .iCloud }
        let isIdle = progress.bytesPerSecond < 1 && estimate.filesPerSecond.map { $0 < 0.1 } ?? true
        guard progress.phase == .copying, progress.downloadsRunning > 0, isIdle else { return nil }
        return progress.closedApp == nil ? .download : .iCloud
    }
}
