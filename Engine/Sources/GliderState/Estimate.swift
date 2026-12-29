import GliderEngine

/// Predicts how long copying will take. Says nothing rather than something that jumps around.
///
/// A small file costs time because of its many requests, a large one because of its size. A minute full of small
/// files says little about the gigabytes that are left, and the other way round. So this looks at everything since
/// the start: contents take as long as at the speed that large amounts have reached, and the rest of the time goes to
/// the number of files.
public struct Estimate: Hashable, Sendable {
    private struct Sample: Hashable, Sendable {
        var time: ContinuousClock.Instant
        var files: Int
        var bytes: Int64
    }

    private struct Slice: Hashable, Sendable {
        var seconds: Double
        var files: Double
        var bytes: Double
        var speed: Double { bytes / seconds }
    }

    static let window = Duration.seconds(60)
    static let slice = Duration.seconds(10)
    /// So many slices have to be complete first.
    static let minimum = 3
    /// Nobody can read a number that changes all the time.
    static let refresh = Duration.seconds(15)

    private var samples: [Sample] = []
    private var sliceStart: Sample?
    private var slices: [Slice] = []
    private var shownAt: ContinuousClock.Instant?
    public private(set) var filesPerSecond: Double?
    /// In whole seconds.
    public private(set) var remaining: Duration?

    mutating func add(_ progress: RunProgress, at now: ContinuousClock.Instant) {
        guard [.copying, .makingAlbums, .checking].contains(progress.phase) else {
            self = Estimate()
            return
        }
        guard !progress.isPaused else {
            // What was measured before stays valid.
            (samples, sliceStart, shownAt) = ([], nil, nil)
            (filesPerSecond, remaining) = (nil, nil)
            return
        }
        let sample = Sample(time: now, files: progress.filesDone, bytes: progress.bytesRead)
        if let last = samples.last {
            // Files that start over count backwards.
            if sample.files < last.files { (samples, sliceStart) = ([], nil) } else if now - last.time < .seconds(1) { return }
        }
        samples.append(sample)
        samples.removeAll { now - $0.time > Self.window }
        let seconds = (now - samples[0].time) / .seconds(1)
        if seconds >= 3 { filesPerSecond = Double(sample.files - samples[0].files) / seconds }
        addSlice(sample)

        if let shownAt, now - shownAt < Self.refresh { return }
        guard let new = prediction(progress) else {
            remaining = nil
            return
        }
        // Meets the new number halfway, so that a single slow file does not move it much.
        let expected = shownAt.flatMap { shownAt in remaining.map { ($0 - (now - shownAt)) / .seconds(1) } }
        remaining = .seconds(Int(max(0, expected.map { ($0 + new) / 2 } ?? new).rounded()))
        shownAt = now
    }

    private mutating func addSlice(_ sample: Sample) {
        guard let start = sliceStart else { return sliceStart = sample }
        let time = sample.time - start.time
        guard time >= Self.slice else { return }
        // The progress comes several times a second. After a longer gap, the Mac was asleep.
        if time < Self.slice * 3 {
            slices.append(Slice(
                seconds: time / .seconds(1), files: Double(sample.files - start.files), bytes: Double(sample.bytes - start.bytes)))
        }
        sliceStart = sample
    }

    private func prediction(_ progress: RunProgress) -> Double? {
        guard slices.count >= Self.minimum, let filesTotal = progress.filesTotal, let bytesTotal = progress.bytesTotal else { return nil }
        let left = (files: Double(max(0, filesTotal - progress.filesDone)), bytes: Double(max(0, bytesTotal - progress.bytesDone)))
        let peak = slices.map(\.speed).max()!
        guard peak > 0 || left.bytes == 0 else { return nil }
        let busy = slices.filter { $0.speed > 0 && $0.speed >= peak / 2 }
        let speed = busy.reduce(0) { $0 + $1.bytes } / max(1, busy.reduce(0) { $0 + $1.seconds })

        let done = slices.reduce(into: (seconds: 0.0, files: 0.0, bytes: 0.0)) {
            $0 = ($0.seconds + $1.seconds, $0.files + $1.files, $0.bytes + $1.bytes)
        }
        guard done.files > 0 || done.bytes > 0 else { return nil }
        let forFiles = max(0, done.seconds - (speed > 0 ? done.bytes / speed : 0))
        return (speed > 0 ? left.bytes / speed : 0) + (done.files > 0 ? left.files * forFiles / done.files : 0)
    }
}
