import Foundation
import Synchronization

public struct RunProgress: Hashable, Sendable {
    public enum Phase: String, Hashable, Sendable {
        case preparing
        /// Finishes or undoes what an interrupted run has left open.
        case recovering
        case scanning
        /// All new folders come first, because files need them.
        case creatingFolders
        case copying
        /// The destination is gone. Glider looks for it again and again.
        case waitingForDestination
        /// Nothing fits on this Mac any more until Photos gives back the space of its downloads.
        case waitingForSpace
        /// Many downloads have failed, or iCloud is busy. Glider asks again after a pause.
        case waitingForICloud
        /// Everything is backed up, and the folders for the albums are brought up to date.
        case makingAlbums
        case finishing
        /// A cleanup deletes copies.
        case removing
        /// An integrity check reads copies.
        case checking
    }

    public internal(set) var phase = Phase.preparing
    public var isPaused = false
    /// What the scan has seen so far.
    public internal(set) var itemsFound = 0
    /// What the scan saw last. Empty before and after the scan.
    public internal(set) var scannedItem: RelativePath?
    /// How many items the last backup found, and how many of them this scan has seen again. New items count in
    /// neither, so one always ends at or below the other.
    public internal(set) var itemsKnown = 0
    public internal(set) var itemsSeenAgain = 0
    /// Folders outside of packages that were created or omitted.
    public internal(set) var foldersDone = 0
    /// Unknown until the scan has finished.
    public internal(set) var foldersTotal: Int?
    /// Files and links that were copied, compared or omitted.
    public internal(set) var filesDone = 0
    public internal(set) var bytesDone: Int64 = 0
    /// Contents that were really read. Unlike `bytesDone`, this never jumps when an item is omitted or starts over.
    public internal(set) var bytesRead: Int64 = 0
    /// Unknown until the scan has finished.
    public internal(set) var filesTotal: Int?
    public internal(set) var bytesTotal: Int64?
    /// Contents read during the last seconds.
    public internal(set) var bytesPerSecond: Double = 0
    public internal(set) var errors = 0
    /// How many files under 64 MB may be copied at once right now. Empty until copying begins.
    public internal(set) var smallCopies: Int?
    /// The same for files from 64 MB.
    public internal(set) var largeCopies: Int?

    /// Files that are on their way from iCloud right now.
    public internal(set) var downloadsRunning = 0
    public internal(set) var downloadsDone = 0
    public internal(set) var downloadedBytes: Int64 = 0
    /// Unknown until the scan has finished.
    public internal(set) var downloadsTotal: Int?
    public internal(set) var downloadBytesTotal: Int64?

    /// Set as long as files have to wait for this app.
    public internal(set) var closedApp: ClosedApp?

    /// How far the scan is, from 0 to 1. Unknown without an earlier backup to go by.
    public var scanned: Double? { itemsKnown > 0 ? Double(itemsSeenAgain) / Double(itemsKnown) : nil }

    public init(
        phase: Phase = .preparing, filesDone: Int = 0, bytesDone: Int64 = 0, filesTotal: Int? = nil, bytesTotal: Int64? = nil,
        bytesPerSecond: Double = 0
    ) {
        self.phase = phase
        self.filesDone = filesDone
        self.bytesDone = bytesDone
        bytesRead = bytesDone
        self.filesTotal = filesTotal
        self.bytesTotal = bytesTotal
        self.bytesPerSecond = bytesPerSecond
    }
}

/// Counts the work of all threads and publishes the numbers four times a second. Only the newest
/// value waits for the reader, so a slow one misses values but holds up nobody.
final class ProgressMeter: Sendable {
    let stream: AsyncStream<RunProgress>
    private let continuation: AsyncStream<RunProgress>.Continuation
    private let state = Mutex(State())
    private let activity = ActivityBuffer()

    private struct State {
        var progress = RunProgress()
        var samples: [(time: ContinuousClock.Instant, bytesRead: Int64)] = []
        var ticker: Task<Void, Never>?
        var times: [RunProgress.Phase: Duration] = [:]
        var phaseStart: ContinuousClock.Instant?

        mutating func enter(_ phase: RunProgress.Phase?) {
            let now = ContinuousClock.now
            if let phaseStart { times[progress.phase, default: .zero] += now - phaseStart }
            phaseStart = phase == nil ? nil : now
            if let phase { progress.phase = phase }
        }
    }

    init() { (stream, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1)) }

    func start() {
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.publish()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        state.withLock {
            $0.ticker = ticker
            $0.enter($0.progress.phase)
        }
        log(.phase(state.withLock { $0.progress.phase }))
    }

    func stop() {
        let ticker = state.withLock { state in
            state.enter(nil)
            return state.ticker
        }
        ticker?.cancel()
        publish()
        continuation.finish()
    }

    func change(_ body: (inout RunProgress) -> Void) {
        let steps = state.withLock { state -> [Activity.Step] in
            var new = state.progress, steps: [Activity.Step] = []
            body(&new)
            if new.phase != state.progress.phase {
                state.enter(new.phase)
                steps.append(.phase(new.phase))
            }
            if new.isPaused != state.progress.isPaused { steps.append(new.isPaused ? .paused : .resumed) }
            state.progress = new
            return steps
        }
        for step in steps { log(step) }
    }

    func log(_ step: Activity.Step, _ path: RelativePath? = nil) { activity.add(Activity(step, path)) }

    /// What has happened since the last call.
    func takeActivity() -> [Activity] { activity.take() }

    /// How long each phase has taken, once the run is over.
    var times: [RunProgress.Phase: Duration] { state.withLock { $0.times } }

    func read(_ count: Int, isDone: Bool) {
        state.withLock {
            $0.progress.bytesRead += Int64(count)
            if isDone { $0.progress.bytesDone += Int64(count) }
        }
    }

    private func publish() {
        let now = ContinuousClock.now
        continuation.yield(state.withLock { state in
            state.samples.append((now, state.progress.bytesRead))
            state.samples.removeAll { now - $0.time > .seconds(5) }
            let first = state.samples[0], seconds = (now - first.time) / .seconds(1)
            state.progress.bytesPerSecond = seconds > 0 ? Double(state.progress.bytesRead - first.bytesRead) / seconds : 0
            return state.progress
        })
    }
}

/// The part of the progress that belongs to one file or package. In the end it counts exactly as much
/// as planned, however often the work started over, or nothing if the work was given up.
final class ProgressPortion: Sendable {
    private let files: Int
    private let bytes: Int64
    /// How much has been counted. Nothing once the end is reached, because an abandoned call may still read.
    private let counted = Mutex<Int64?>(0)
    private let meter: ProgressMeter

    init(files: Int, bytes: Int64, of meter: ProgressMeter) {
        self.files = files
        self.bytes = bytes
        self.meter = meter
    }

    func read(_ count: Int) {
        counted.withLock {
            $0? += Int64(count)
            meter.read(count, isDone: $0 != nil)
        }
    }

    func takeBack(_ count: Int64) {
        counted.withLock {
            guard $0 != nil else { return }
            $0? -= count
            meter.change { $0.bytesDone -= count }
        }
    }

    /// Everything is copied, compared or omitted.
    func finish() { end(files: files, bytes: bytes) }

    /// Takes everything back, unless it is finished. For work that was stopped or comes again later.
    func giveUp() { end(files: 0, bytes: 0) }

    private func end(files: Int, bytes: Int64) {
        counted.withLock {
            guard let before = $0 else { return }
            $0 = nil
            meter.change {
                $0.bytesDone += bytes - before
                $0.filesDone += files
            }
        }
    }
}
