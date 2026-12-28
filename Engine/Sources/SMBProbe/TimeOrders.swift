import Darwin
import Foundation

/// Finds out which order of writing, closing, renaming and setting the time keeps the time that was set.
struct TimeOrders {
    let run: RunFolder
    let options: Options
    let log: @Sendable (String) -> Void

    enum Step: String { case write, uncachedWrite = "uncached write", fsync, setOpen = "set on open file", close, set, rename, xattr }

    static let orders: [[Step]] = [
        [.write, .close],
        [.write, .setOpen, .close],
        [.write, .fsync, .setOpen, .close],
        [.write, .close, .set],
        [.write, .fsync, .close, .set],
        [.uncachedWrite, .close, .set],
        [.write, .close, .set, .rename],
        [.write, .close, .rename, .set],
        [.write, .setOpen, .close, .rename, .set],
        [.write, .fsync, .close, .rename, .set],
        [.write, .close, .rename, .xattr, .set],
        [.write, .close, .xattr, .rename, .set],
        [.uncachedWrite, .setOpen, .close],
        [.uncachedWrite, .fsync, .setOpen, .close],
        [.uncachedWrite, .close, .set, .rename],
        [.uncachedWrite, .close, .xattr, .set, .rename],
        [.uncachedWrite, .close, .rename, .set],
        [.uncachedWrite, .fsync, .close, .set, .rename],
    ]

    private struct Written: Sendable { let order: Int; let index: Int; let cost: Double; let first: Int64 }

    func measure() throws {
        for workers in [1, 8] { try measure(workers: workers) }
    }

    private func measure(workers: Int) throws {
        let folder = "\(run.path)/times-\(workers)"
        try makeFolder(folder)
        let count = options.samples
        let payload = Payload(count: 2 << 20)
        let failures = Shared<[String]>([])
        // Each worker handles one file per order in turn, so drift hits all orders equally.
        let options = options
        let written = onThreads(workers) { worker -> [Written] in
            var result: [Written] = []
            for index in stride(from: worker, to: count, by: workers) {
                for order in options.orders {
                    do { result.append(try Self.carryOut(order, index, folder, payload)) } catch {
                        failures.update { $0.append("\(error)") }
                    }
                }
            }
            return result
        }.flatMap { $0 }
        for failure in Set(failures.value) { log("time orders, failure: \(failure)") }
        report(written, folder, "\(workers) worker(s), at once", reopen: false)
        log("waiting \(options.wait) s")
        sleep(UInt32(options.wait))
        // Opening makes the server report the attributes again instead of macOS answering from its cache.
        report(written, folder, "\(workers) worker(s), after pause and reopening", reopen: true)
    }

    private static func path(_ folder: String, _ order: Int, _ index: Int) -> String { "\(folder)/\(order)-\(index)" }
    private static func wanted(_ index: Int) -> Int64 { 1_700_000_000_000_000_000 + Int64(index) * 1_000_000_100 }

    private static func carryOut(_ order: Int, _ index: Int, _ folder: String, _ payload: Payload) throws -> Written {
        let final = path(folder, order, index)
        var current = orders[order].contains(.rename) ? final + ".staged" : final
        let time = times(wanted(index))
        let cost = try milliseconds {
            let fd = try check(open(current, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644), "open")
            var isOpen = true
            defer { if isOpen { close(fd) } }
            for step in orders[order] {
                switch step {
                case .write: try payload.write(SmallFiles.size(of: index), seed: index, to: fd)
                case .uncachedWrite:
                    try check(fcntl(fd, F_NOCACHE, 1), "F_NOCACHE")
                    try payload.write(SmallFiles.size(of: index), seed: index, to: fd)
                case .fsync: try check(Darwin.fsync(fd), "fsync")
                case .setOpen: try check(futimens(fd, time), "futimens")
                case .close:
                    isOpen = false
                    try check(Darwin.close(fd), "close")
                case .set: try check(utimensat(AT_FDCWD, current, time, 0), "utimensat")
                case .xattr: try check(setxattr(current, "org.glider.test", "v", 1, 0, XATTR_NOFOLLOW), "setxattr")
                case .rename:
                    try check(Darwin.rename(current, final), "rename")
                    current = final
                }
            }
        }
        return Written(order: order, index: index, cost: cost, first: modificationTime(try info(final)))
    }

    private func report(_ written: [Written], _ folder: String, _ when: String, reopen: Bool) {
        for order in options.orders {
            var moved: [Double] = [], lost: [Int] = [], kept: [Int] = [], wrongSize = 0, unreadable = 0
            let files = written.filter { $0.order == order }
            for file in files {
                let path = Self.path(folder, order, file.index)
                guard var after = try? info(path) else { unreadable += 1; continue }
                if reopen {
                    let fd = open(path, O_RDONLY | O_CLOEXEC)
                    guard fd >= 0 else { unreadable += 1; continue }
                    fstat(fd, &after)
                    close(fd)
                }
                let size = SmallFiles.size(of: file.index)
                if Int(after.st_size) != size { wrongSize += 1 }
                let time = modificationTime(after)
                if time != file.first { moved.append(Double(time - file.first) / 1e6) }
                if time == Self.wanted(file.index) { kept.append(size) } else { lost.append(size) }
            }
            let name = Self.orders[order].map(\.rawValue).joined(separator: ", ")
            var line = "\(when), \"\(name)\": \(files.count) files, time lost \(lost.count), changed since first look \(moved.count), wrong size \(wrongSize), unreadable \(unreadable)"
            if !Self.orders[order].contains(where: { $0 == .set || $0 == .setOpen }), let summary = Summary(moved) { line += ", change in ms \(summary.spread)" }
            if !lost.isEmpty, !kept.isEmpty {
                line += ", sizes lost \(lost.min()!) to \(lost.max()!), sizes kept \(kept.min()!) to \(kept.max()!)"
            }
            if !reopen, let cost = Summary(files.map(\.cost)) { line += ", cost median \(format(cost.median)) ms, p95 \(format(cost.p95)) ms" }
            log("order \(order), " + line)
        }
    }
}
