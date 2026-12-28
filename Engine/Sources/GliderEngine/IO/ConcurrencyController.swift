/// Finds out how many files to copy at once. It only sees how much was done in how much time, so it
/// needs neither a clock nor threads.
///
/// It tries two workers more or fewer and keeps a new number only if the throughput clearly rises.
/// Otherwise it goes back and waits longer before the next attempt. In doubt, nothing changes.
///
/// Throughput means files and bytes together. Creating and renaming a small file on a NAS takes far longer
/// than its contents, so bytes alone would mostly show which sizes happened to come up. Files alone would
/// call every larger file a slowdown.
public struct ConcurrencyController: Sendable {
    /// What happened since the last sample.
    public struct Sample: Sendable {
        public var seconds: Double
        /// Finished files and folders.
        public var files: Int
        public var bytes: Int64
        /// False if the workers did not have enough to do the whole time, or something other than copying.
        public var isSteady: Bool

        public init(seconds: Double, files: Int, bytes: Int64, isSteady: Bool) {
            self.seconds = seconds
            self.files = files
            self.bytes = bytes
            self.isSteady = isSteady
        }
    }

    /// Measured on a NAS: with 8 workers, a small file takes about 1/15 second, and in this time one
    /// stream moves about 1 MB.
    private static let bytesPerFile = 1e6
    private static let windowSeconds = 10.0
    /// A window with less than this lasts longer. The unit is one small file or 1 MB.
    private static let leastWork = 20.0
    /// Equal settings differed by 20 percent from window to window, so one window decides nothing.
    private static let windowsPerMeasurement = 3
    /// Going from 14 to 16 workers can bring 14 percent at most.
    private static let clearRise = 1.12
    /// Without a new number of workers, only the connection or the server can be the reason. It takes a
    /// larger difference to look into that.
    private static let clearFallByItself = 0.7, clearRiseByItself = 1.4
    /// Shares of contents in the work that differ more than this cannot be compared.
    private static let comparableMix = 0.25
    private static let longestWait = 32

    private struct Amount {
        var seconds = 0.0, files = 0.0, bytes = 0.0
        var work: Double { files + bytes / bytesPerFile }
        var rate: Double { work / seconds }
        /// From 0 for tiny files to 1 for huge ones.
        var mix: Double { bytes / bytesPerFile / work }

        mutating func add(_ other: Amount) {
            seconds += other.seconds
            files += other.files
            bytes += other.bytes
        }
    }

    public let range: ClosedRange<Int>
    /// How many workers there should be now.
    public private(set) var count: Int

    private var window = Amount()
    private var measurement = Amount()
    private var windows = 0
    /// What the last kept number of workers achieved.
    private var reference: (rate: Double, mix: Double)?
    /// The number to go back to. Empty if no attempt is under way.
    private var before: Int?
    private var step = 2
    /// Measurements until the next attempt.
    private var wait = 1
    private var nextWait = 1

    public init(range: ClosedRange<Int>, start: Int) {
        precondition(range.lowerBound > 0, "Waiting work would never run")
        self.range = range
        count = min(max(start, range.lowerBound), range.upperBound)
    }

    public mutating func add(_ sample: Sample) {
        guard sample.isSteady else {
            window = Amount()
            return
        }
        window.add(Amount(seconds: sample.seconds, files: Double(sample.files), bytes: Double(sample.bytes)))
        guard window.seconds >= Self.windowSeconds, window.work >= Self.leastWork else { return }
        measurement.add(window)
        window = Amount()
        windows += 1
        guard windows == Self.windowsPerMeasurement else { return }
        let result = (rate: measurement.rate, mix: measurement.mix)
        startMeasuring()
        if let before { judge(result, before) } else { watch(result) }
    }

    /// The server or the way to it could not cope, or the connection is simply gone. Both look the same.
    public mutating func connectionFailed() {
        count = max(range.lowerBound, count / 2)
        before = nil
        reference = nil
        step = 2
        nextWait = min(max(nextWait, 2) * 2, Self.longestWait)
        wait = nextWait
        startMeasuring()
    }

    private mutating func startMeasuring() {
        window = Amount()
        measurement = Amount()
        windows = 0
    }

    /// Ends an attempt, or goes on in the same direction.
    private mutating func judge(_ result: (rate: Double, mix: Double), _ before: Int) {
        guard let reference, abs(result.mix - reference.mix) <= Self.comparableMix else {
            // Larger or smaller files than before. Nobody can tell what the workers have to do with it.
            goBack(to: before)
            reference = nil
            wait = 1
            return
        }
        if result.rate >= reference.rate * Self.clearRise {
            self.reference = result
            nextWait = max(nextWait / 2, 1)
            if !startAttempt() { settle() }
        } else {
            goBack(to: before)
            settle()
        }
    }

    private mutating func goBack(to count: Int) {
        self.count = count
        before = nil
    }

    /// The next attempt goes the other way, after a while.
    private mutating func settle() {
        before = nil
        step = -step
        wait = nextWait
        nextWait = min(nextWait * 2, Self.longestWait)
    }

    private mutating func watch(_ result: (rate: Double, mix: Double)) {
        wait -= 1
        if let reference, abs(result.mix - reference.mix) <= Self.comparableMix {
            let change = result.rate / reference.rate
            if change < Self.clearFallByItself { (step, wait) = (-2, 0) }
            if change > Self.clearRiseByItself { (step, wait) = (2, 0) }
        }
        reference = result
        guard wait <= 0 else { return }
        if !startAttempt() {
            step = -step
            if !startAttempt() { settle() }
        }
    }

    /// Returns false at the end of the range.
    private mutating func startAttempt() -> Bool {
        let next = min(max(count + step, range.lowerBound), range.upperBound)
        guard next != count else { return false }
        before = count
        count = next
        return true
    }
}
