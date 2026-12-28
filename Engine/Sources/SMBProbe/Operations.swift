import Darwin
import Foundation

/// Costs of single operations, one at a time unless stated otherwise.
struct Operations {
    let run: RunFolder
    let options: Options
    let log: @Sendable (String) -> Void

    func measure() throws {
        let base = run.path + "/operations"
        try makeFolder(base)
        let samples = options.samples

        try report("mkdir, one worker", (0..<samples).map { index in
            try milliseconds { try makeFolder("\(base)/d\(index)") }
        })
        let start = now()
        _ = onThreads(8) { worker in
            for index in 0..<samples / 8 { try? makeFolder("\(base)/p\(worker)-\(index)") }
        }
        log("mkdir, 8 workers: \(format(Double(samples / 8 * 8) / (Double(now() - start) / 1e9))) folders/s")

        // Three folders that have never been listed, so the first listing must ask the server.
        let folders = (0..<3).map { "\(base)/list\($0)" }
        let perFolder = 500
        for folder in folders {
            try makeFolder(folder)
            let failed = onThreads(16) { worker -> String? in
                for index in stride(from: worker, to: perFolder, by: 16) {
                    do { try makeFile("\(folder)/f\(index)") } catch { return "\(error)" }
                }
                return nil
            }
            if let error = failed.compactMap({ $0 }).first { log("creating files to list failed: \(error)") }
        }
        try report("stat directly after creating", (0..<samples).map { index in
            try milliseconds { _ = try info("\(folders[0])/f\(index)") }
        })
        try report("stat of a missing name", (0..<samples).map { index in
            milliseconds {
                var status = stat()
                _ = lstat("\(base)/missing\(index)", &status)
            }
        })
        log("waiting \(options.wait) s so cached attributes expire")
        sleep(UInt32(options.wait))
        try report("stat after the wait, one worker", (0..<samples).map { index in
            try milliseconds { _ = try info("\(folders[0])/f\(index)") }
        })
        try report("same stat again", (0..<samples).map { index in
            try milliseconds { _ = try info("\(folders[0])/f\(index)") }
        })
        for folder in folders {
            for attempt in ["first", "repeated"] {
                var count = 0
                let names = try milliseconds { count = try list(folder).count }
                log("listing \(count) names, \(attempt): \(format(names)) ms")
            }
        }
        try report("stat after listing the folder", (0..<samples).map { index in
            try milliseconds { _ = try info("\(folders[1])/f\(index)") }
        })
        for (index, folder) in folders.enumerated() {
            var count = 0
            let time = try milliseconds { count = try bulk(folder) }
            log("getattrlistbulk with size, times and ID, folder \(index): \(count) entries in \(format(time)) ms")
        }

        try opens(base, samples)
        try flushes(base, samples)
        try renames(base, samples)
        try report("unlink, one worker", (0..<samples).map { index in
            try milliseconds { try check(unlink("\(folders[2])/f\(index)"), "unlink") }
        })
        try attributes(base, samples / 2)
    }

    private func report(_ name: String, _ values: [Double]) throws {
        if let summary = Summary(values) { log("\(name): \(summary.latency)") }
    }

    /// Creating is the most expensive step for small files, so this looks for a cheaper way to do it.
    private func opens(_ base: String, _ samples: Int) throws {
        let create = O_WRONLY | O_CREAT | O_CLOEXEC
        let variants: [(name: String, flags: Int32, mode: mode_t, exists: Bool)] = [
            ("create with O_EXCL, mode 644", create | O_EXCL, 0o644, false),
            ("create without O_EXCL, mode 644", create, 0o644, false),
            ("create with O_EXCL, mode 700", create | O_EXCL, 0o700, false),
            ("open an existing file for writing", O_WRONLY | O_CLOEXEC, 0, true),
            ("open an existing file for reading", O_RDONLY | O_CLOEXEC, 0, true),
        ]
        var times = [[Double]](repeating: [], count: variants.count)
        for index in 0..<samples {
            for (number, variant) in variants.enumerated() {
                let path = "\(base)/open-\(number)-\(index)"
                if variant.exists { try makeFile(path) }
                times[number].append(try milliseconds { close(try check(open(path, variant.flags, variant.mode), "open")) })
            }
        }
        for (number, variant) in variants.enumerated() { try report(variant.name + ", including close", times[number]) }
    }

    /// Alternates the variants so drift hits all of them equally.
    private func flushes(_ base: String, _ samples: Int) throws {
        let payload = Payload(count: 2 << 20)
        var times: [String: [Double]] = [:]
        for index in 0..<samples {
            for variant in ["none", "fsync", "F_FULLFSYNC"] {
                let fd = try check(open("\(base)/flush-\(variant)-\(index)", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644), "open")
                defer { close(fd) }
                try payload.write(16384, seed: index, to: fd)
                times[variant, default: []].append(try milliseconds {
                    if variant == "fsync" { try check(fsync(fd), "fsync") }
                    if variant == "F_FULLFSYNC" { try check(fcntl(fd, F_FULLFSYNC), "F_FULLFSYNC") }
                })
            }
        }
        try report("fsync after writing 16 KB", times["fsync"]!)
        try report("F_FULLFSYNC after writing 16 KB", times["F_FULLFSYNC"]!)
    }

    private func renames(_ base: String, _ samples: Int) throws {
        for index in 0..<samples { for kind in ["a", "b", "c", "old"] { try makeFile("\(base)/r-\(kind)\(index)") } }
        var plain: [Double] = [], exclusive: [Double] = [], replacing: [Double] = []
        for index in 0..<samples {
            plain.append(try milliseconds { try check(rename("\(base)/r-a\(index)", "\(base)/r-a-new\(index)"), "rename") })
            var refused = false
            let time = milliseconds {
                refused = renamex_np("\(base)/r-b\(index)", "\(base)/r-b-new\(index)", UInt32(RENAME_EXCL)) != 0
            }
            if !refused { exclusive.append(time) }
            replacing.append(try milliseconds { try check(rename("\(base)/r-c\(index)", "\(base)/r-old\(index)"), "rename over") })
        }
        try report("rename to a free name", plain)
        if exclusive.isEmpty { log("rename with RENAME_EXCL: refused every time") }
        try report("rename with RENAME_EXCL", exclusive)
        try report("rename over an existing file", replacing)
    }

    private func attributes(_ base: String, _ samples: Int) throws {
        let value = [UInt8](repeating: 7, count: 64)
        var set: [Double] = [], get: [Double] = [], names: [Double] = []
        for index in 0..<samples { try makeFile("\(base)/x\(index)") }
        for index in 0..<samples {
            let path = "\(base)/x\(index)"
            set.append(try milliseconds { try check(setxattr(path, "org.glider.test", value, value.count, 0, XATTR_NOFOLLOW), "setxattr") })
            var buffer = [UInt8](repeating: 0, count: 256)
            get.append(milliseconds { _ = getxattr(path, "org.glider.test", &buffer, buffer.count, 0, XATTR_NOFOLLOW) })
            names.append(milliseconds { _ = listxattr(path, nil, 0, XATTR_NOFOLLOW) })
        }
        try report("setxattr 64 bytes", set)
        try report("getxattr 64 bytes", get)
        try report("listxattr", names)
    }

    /// Reads names, sizes, times and IDs with as few requests as macOS allows.
    private func bulk(_ path: String) throws -> Int {
        let fd = try check(open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC), "open folder")
        defer { close(fd) }
        var wanted = attrlist()
        wanted.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        wanted.commonattr = attrgroup_t(bitPattern: ATTR_CMN_NAME) | attrgroup_t(bitPattern: ATTR_CMN_MODTIME)
            | attrgroup_t(bitPattern: ATTR_CMN_FILEID) | ATTR_CMN_RETURNED_ATTRS
        wanted.fileattr = attrgroup_t(bitPattern: ATTR_FILE_DATALENGTH)
        var buffer = [UInt8](repeating: 0, count: 256 << 10)
        var total = 0
        while true {
            let count = getattrlistbulk(fd, &wanted, &buffer, buffer.count, 0)
            if count < 0 { throw CallError.last("getattrlistbulk") }
            if count == 0 { return total }
            total += Int(count)
        }
    }
}
