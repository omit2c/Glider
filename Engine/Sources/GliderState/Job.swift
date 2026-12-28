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
    public private(set) var isStopping = false
    public private(set) var isPaused = false
    public var canPause: Bool { pauseWork != nil && !isStopping }

    @ObservationIgnored private var isWorking = false
    @ObservationIgnored private let pauseWork: (@Sendable (Bool) async -> Void)?
    @ObservationIgnored private var stopWork: (@Sendable () -> Void)?
    @ObservationIgnored var phaseChanged: (() -> Void)?
    /// Keeps an idle Mac from falling asleep as long as there is work to do.
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    var keepsAwake: Bool { activity != nil }

    /// `pause` gets true to pause and false to go on.
    init(_ kind: Kind, pause: (@Sendable (Bool) async -> Void)? = nil) {
        self.kind = kind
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
        _ progress: AsyncStream<RunProgress>, _ work: @escaping @Sendable () async -> Value
    ) async -> Value {
        let task = Task { await work() }
        stopWork = { task.cancel() }
        if isStopping { task.cancel() }
        isWorking = true
        stayAwake()
        let watcher = Task { for await value in progress { update(value) } }
        let value = await task.value
        watcher.cancel()
        stopWork = nil
        isWorking = false
        stayAwake()
        return value
    }

    public func pause() { setPaused(true) }
    public func resume() { setPaused(false) }

    private func setPaused(_ value: Bool) {
        guard let pauseWork, isPaused != value, !isStopping else { return }
        isPaused = value
        stayAwake()
        Task { await pauseWork(value) }
    }

    /// Not while paused or without a destination, which could take hours.
    private func stayAwake() {
        let isNeeded = isWorking && !isPaused && progress.phase != .waitingForDestination
        if isNeeded, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Glider is copying files")
        } else if !isNeeded, let old = activity {
            ProcessInfo.processInfo.endActivity(old)
            activity = nil
        }
    }

    /// Ends the job in a controlled way, which can take a moment.
    public func stop() {
        isStopping = true
        stopWork?()
    }

    /// What holds up the job, if it is something the user can understand and maybe change.
    public enum Bottleneck: Hashable, Sendable { case paused, destination, iCloud }

    public var bottleneck: Bottleneck? {
        if isPaused { return .paused }
        if progress.phase == .waitingForDestination { return .destination }
        let isIdle = progress.bytesPerSecond < 1 && estimate.filesPerSecond.map { $0 < 0.1 } ?? true
        return progress.phase == .copying && progress.downloadsRunning > 0 && isIdle ? .iCloud : nil
    }
}

/// Predicts how long copying will take. Says nothing rather than something that jumps around.
public struct Estimate: Hashable, Sendable {
    private struct Sample: Hashable, Sendable {
        var time: ContinuousClock.Instant
        var files: Int
        var bytes: Int64
    }

    static let window = Duration.seconds(60)
    static let minimum = Duration.seconds(30)

    private var samples: [Sample] = []
    public private(set) var filesPerSecond: Double?
    public private(set) var remaining: Duration?

    mutating func add(_ progress: RunProgress, at now: ContinuousClock.Instant) {
        guard [.copying, .checking].contains(progress.phase), !progress.isPaused else {
            self = Estimate()
            return
        }
        // Files that start over count backwards.
        if let last = samples.last, progress.filesDone < last.files { samples = [] }
        if samples.last.map({ now - $0.time >= .seconds(1) }) ?? true {
            samples.append(Sample(time: now, files: progress.filesDone, bytes: progress.bytesDone))
        }
        samples.removeAll { now - $0.time > Self.window }
        guard let first = samples.first else { return }
        let seconds = (now - first.time) / .seconds(1)
        guard seconds >= 3 else { return }
        let files = Double(progress.filesDone - first.files) / seconds
        filesPerSecond = files
        remaining = nil
        guard now - first.time >= Self.minimum, let filesTotal = progress.filesTotal, let bytesTotal = progress.bytesTotal else { return }
        // Small files cost time each, large ones by their size. Whatever takes longer decides.
        let bytes = Double(progress.bytesDone - first.bytes) / seconds
        let left = (files: Double(filesTotal - progress.filesDone), bytes: Double(bytesTotal - progress.bytesDone))
        guard left.files <= 0 || files > 0, left.bytes <= 0 || bytes > 0 else { return }
        let time = max(left.files > 0 ? left.files / files : 0, left.bytes > 0 ? left.bytes / bytes : 0)
        remaining = .seconds(time)
    }
}
