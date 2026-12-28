import Darwin
import Foundation
import Synchronization

struct SmallFiles {
    let run: RunFolder
    let options: Options
    let log: @Sendable (String) -> Void
    let payload = Payload()

    enum Step: Int, CaseIterable { case create, write, fsync, close, setTimes, rename }

    struct Setting: Hashable, CustomStringConvertible {
        let workers: Int
        let mode: SmallFileMode
        let layout: FolderLayout
        var description: String { "\(mode.rawValue), \(layout.rawValue) folder, workers \(workers)" }
    }

    struct WorkerResult: Sendable {
        var files = 0
        var bytes = 0
        var failures = 0
        var firstFailure: String?
        var steps = [[Double]](repeating: [], count: Step.allCases.count)

        mutating func add(_ other: WorkerResult) {
            files += other.files
            bytes += other.bytes
            failures += other.failures
            firstFailure = firstFailure ?? other.firstFailure
            for index in steps.indices { steps[index] += other.steps[index] }
        }
    }

    final class Counter: Sendable {
        let value = Atomic<Int>(0)
        func next() -> Int { value.add(1, ordering: .relaxed).oldValue }
    }

    /// 4 to 32 KB. The same index has the same size in every setting.
    static func size(of index: Int) -> Int {
        var generator = SeededGenerator(state: UInt64(index))
        return Int.random(in: 4096...32768, using: &generator)
    }

    func measure() throws {
        let base = run.path + "/small"
        try makeFolder(base)
        let groups = options.modes.flatMap { mode in options.layouts.map { (mode: mode, layout: $0) } }
        let settings = groups.flatMap { group in options.workers.map { Setting(workers: $0, mode: group.mode, layout: group.layout) } }
        var generator = SeededGenerator(state: options.seed)
        var files: [Setting: [Double?]] = [:]
        var megabytes: [Setting: [Double]] = [:]
        var totals: [Setting: WorkerResult] = [:]

        // The first files after a pause can be slower, so a short warm-up is not counted.
        _ = try measureOnce(Setting(workers: 4, mode: .direct, layout: .shared), folder: base + "/warmup", seconds: 2)

        for round in 1...options.rounds {
            for setting in settings.shuffled(using: &generator) {
                let folder = "\(base)/r\(round)-\(setting.mode.rawValue)-\(setting.layout.rawValue)-\(setting.workers)"
                let roundTrip = try missingLookup(in: run.path, count: 5)
                let (result, seconds) = try measureOnce(setting, folder: folder, seconds: options.seconds)
                let rate = Double(result.files) / seconds
                files[setting, default: []].append(result.failures == 0 ? rate : nil)
                megabytes[setting, default: []].append(Double(result.bytes) / 1e6 / seconds)
                totals[setting, default: WorkerResult()].add(result)
                log("round \(round) \(setting): \(result.files) files in \(format(seconds)) s, \(format(rate)) files/s, \(format(Double(result.bytes) / 1e6 / seconds)) MB/s, failures \(result.failures)\(result.firstFailure.map { " first: \($0)" } ?? ""), lookup before \(format(roundTrip)) ms")
            }
        }
        log("-- summary: median (lowest to highest) over \(options.rounds) rounds, speedup against the smallest worker count of the same mode and layout in the same round")
        for (mode, layout) in groups {
            let baseline = files[Setting(workers: options.workers.min()!, mode: mode, layout: layout)] ?? []
            for workers in options.workers {
                let setting = Setting(workers: workers, mode: mode, layout: layout)
                guard let rates = files[setting], let rate = Summary(rates.compactMap { $0 }),
                      let speed = Summary(megabytes[setting] ?? []), let total = totals[setting] else { continue }
                let gain = Summary(speedups(rates, over: baseline))?.spread ?? "none"
                log("\(setting): files/s \(rate.spread); MB/s \(speed.spread); speedup \(gain); files \(total.files)")
            }
        }
        log("-- latency per step in ms: median / p95, and share of the time per file")
        for setting in settings {
            guard let total = totals[setting] else { continue }
            let sum = total.steps.joined().reduce(0, +)
            let parts = Step.allCases.compactMap { step -> String? in
                let values = total.steps[step.rawValue]
                guard let summary = Summary(values) else { return nil }
                return "\(step) \(format(summary.median))/\(format(summary.p95)) \(Int((values.reduce(0, +) / sum * 100).rounded()))%"
            }
            log("\(setting): " + parts.joined(separator: ", "))
        }
        for setting in settings { verify(setting, "\(base)/r1-\(setting.mode.rawValue)-\(setting.layout.rawValue)-\(setting.workers)") }
    }

    /// Reopens up to 40 files of the first round and checks size and time as the server reports them now.
    private func verify(_ setting: Setting, _ folder: String) {
        var checked = 0, wrong = 0
        for index in 0..<40 {
            for worker in 0..<setting.workers {
                let fd = open(Self.paths(index, worker, setting, folder).final, O_RDONLY | O_CLOEXEC)
                guard fd >= 0 else { continue }
                var status = stat()
                fstat(fd, &status)
                close(fd)
                checked += 1
                if Int(status.st_size) != Self.size(of: index) || modificationTime(status) != Self.time(of: index) { wrong += 1 }
                break
            }
        }
        log("size and time checked again, \(setting): \(checked) files, \(wrong) wrong")
    }

    static func time(of index: Int) -> Int64 { 1_700_000_000_000_000_000 + Int64(index) * 1_000_000_100 }

    private static func paths(_ index: Int, _ worker: Int, _ setting: Setting, _ folder: String) -> (staging: String, final: String) {
        let own = "/w\(worker)"
        return ("\(folder)/staging\(setting.layout == .shared ? "" : own)/\(index)",
                "\(folder)/final\(setting.layout == .perWorker ? own : "")/file-\(index).bin")
    }

    /// Median time to look up a name that does not exist. Shows how the connection drifts.
    private func missingLookup(in folder: String, count: Int) throws -> Double {
        Summary((0..<count).map { _ in
            milliseconds {
                var status = stat()
                _ = lstat("\(folder)/missing-\(UUID().uuidString)", &status)
            }
        })!.median
    }

    private func measureOnce(_ setting: Setting, folder: String, seconds: Double) throws -> (WorkerResult, Double) {
        try makeFolder(folder)
        try makeFolder(folder + "/final")
        if setting.mode != .direct { try makeFolder(folder + "/staging") }
        for worker in 0..<setting.workers {
            if setting.layout == .perWorker { try makeFolder("\(folder)/final/w\(worker)") }
            if setting.layout != .shared, setting.mode != .direct { try makeFolder("\(folder)/staging/w\(worker)") }
        }
        let counter = Counter()
        let limit = options.files
        let payload = payload
        let start = now()
        let deadline = start + UInt64(seconds * 1e9)
        let results = onThreads(setting.workers) { worker in
            var result = WorkerResult()
            while now() < deadline, result.failures < 5 {
                let index = counter.next()
                guard index < limit else { break }
                do {
                    result.bytes += try Self.writeFile(index, worker, setting, folder, payload, &result.steps)
                    result.files += 1
                } catch {
                    result.failures += 1
                    result.firstFailure = result.firstFailure ?? "\(error)"
                }
            }
            return result
        }
        let elapsed = Double(now() - start) / 1e9
        var total = WorkerResult()
        results.forEach { total.add($0) }
        return (total, elapsed)
    }

    private static func writeFile(
        _ index: Int, _ worker: Int, _ setting: Setting, _ folder: String, _ payload: Payload, _ steps: inout [[Double]]
    ) throws(CallError) -> Int {
        let size = size(of: index)
        let mode = setting.mode
        let (staging, final) = paths(index, worker, setting, folder)
        let target = mode == .direct ? final : staging
        var clock = now()
        func mark(_ step: Step) {
            let end = now()
            steps[step.rawValue].append(Double(end - clock) / 1e6)
            clock = end
        }
        let fd = try check(open(target, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644), "open")
        mark(.create)
        do {
            // Without F_NOCACHE the server overwrites the time two seconds later. See `TimeOrders`.
            try check(fcntl(fd, F_NOCACHE, 1), "F_NOCACHE")
            try payload.write(size, seed: index, to: fd)
            mark(.write)
            if mode == .stagedFsync {
                try check(Darwin.fsync(fd), "fsync")
                mark(.fsync)
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        clock = now()
        try check(Darwin.close(fd), "close")
        mark(.close)
        try check(utimensat(AT_FDCWD, target, times(time(of: index)), 0), "utimensat")
        mark(.setTimes)
        if mode != .direct {
            try check(Darwin.rename(target, final), "rename")
            mark(.rename)
        }
        return size
    }
}
