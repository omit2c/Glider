import Darwin
import Foundation

struct LargeFiles {
    let run: RunFolder
    let options: Options
    let log: @Sendable (String) -> Void
    let payload = Payload()

    func measure() throws {
        let base = run.path + "/large"
        try makeFolder(base)
        let size = options.largeMegabytes * 1_000_000
        var generator = SeededGenerator(state: options.seed)
        var rates: [Int: [Double]] = [:]
        for round in 1...options.rounds {
            for parallel in options.largeParallel.shuffled(using: &generator) {
                let payload = payload
                let start = now()
                let results = onThreads(parallel) { worker -> Result<(write: Double, fsync: Double, close: Double), any Error> in
                    Result {
                        let path = "\(base)/r\(round)-p\(parallel)-\(worker).bin"
                        let fd = try check(open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644), "open")
                        var closed = false
                        defer { if !closed { close(fd) } }
                        let write = try milliseconds { try payload.write(size, seed: worker + round * 10, to: fd) }
                        let fsync = try milliseconds { try check(Darwin.fsync(fd), "fsync") }
                        let close = try milliseconds { closed = true; try check(Darwin.close(fd), "close") }
                        return (write, fsync, close)
                    }
                }
                let seconds = Double(now() - start) / 1e9
                let phases = try results.map { try $0.get() }
                let rate = Double(size * parallel) / 1e6 / seconds
                rates[parallel, default: []].append(rate)
                let detail = phases.map { "write \(format($0.write / 1000)) s, fsync \(format($0.fsync)) ms, close \(format($0.close)) ms" }
                log("round \(round) files at once \(parallel): \(parallel) x \(options.largeMegabytes) MB in \(format(seconds)) s, \(format(rate)) MB/s [\(detail.joined(separator: "; "))]")
                // Removed right away so the run does not pile up gigabytes on the NAS.
                for worker in 0..<parallel { unlink("\(base)/r\(round)-p\(parallel)-\(worker).bin") }
            }
        }
        log("-- summary: median (lowest to highest) over \(options.rounds) rounds")
        for parallel in options.largeParallel {
            if let summary = Summary(rates[parallel] ?? []) { log("large files at once \(parallel): MB/s \(summary.spread)") }
        }
    }
}
