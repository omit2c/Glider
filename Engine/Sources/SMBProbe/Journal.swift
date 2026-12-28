import Darwin
import Foundation

/// Cost of making journal lines durable, for the batch sizes the plan proposes.
struct Journal {
    let run: RunFolder
    let options: Options
    let log: @Sendable (String) -> Void

    func measure() throws {
        let path = run.path + "/journal.jsonl"
        let fd = try check(open(path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_CLOEXEC, 0o644), "open")
        defer { close(fd) }
        let line = Array((String(repeating: "j", count: 299) + "\n").utf8)
        var append: [String: [Double]] = [:], flush: [String: [Double]] = [:]
        var expected = 0
        for _ in 0..<options.samples {
            for lines in [1, 256] {
                for kind in ["fsync", "F_FULLFSYNC"] {
                    let batch = [UInt8](repeatElement(line, count: lines).joined())
                    let name = "\(lines) lines of 300 bytes, \(kind)"
                    append[name, default: []].append(try milliseconds {
                        if write(fd, batch, batch.count) != batch.count { throw CallError.last("append") }
                    })
                    flush[name, default: []].append(try milliseconds {
                        if kind == "fsync" { try check(fsync(fd), "fsync") } else { try check(fcntl(fd, F_FULLFSYNC), "F_FULLFSYNC") }
                    })
                    expected += batch.count
                }
            }
        }
        for name in append.keys.sorted() {
            log("journal \(name): append \(Summary(append[name]!)!.latency); flush \(Summary(flush[name]!)!.latency)")
        }
        let size = try Int(info(path).st_size)
        log("journal size after all appends: \(size) bytes, expected \(expected)")
    }
}
