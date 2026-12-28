import Darwin
import Foundation

/// Answers yes-or-no questions about the share. Values are read twice: at once, when macOS may answer from its
/// own cache, and again after a pause that lets cached attributes expire.
struct Behavior {
    let run: RunFolder
    let options: Options
    let log: @Sendable (String) -> Void

    func examine() throws {
        let base = run.path + "/behavior"
        try makeFolder(base)
        var later: [() throws -> Void] = []
        let parts: [(String, (String) throws -> [() throws -> Void])] = [
            ("rename", renames), ("exclusive create", exclusiveCreate), ("times", timePrecision),
            ("unicode", unicodeNames), ("case", caseNames), ("special", specialNames), ("links", links),
            ("xattr", extendedAttributes), ("inode", inodes), ("mode", modes),
        ]
        for (name, part) in parts {
            let folder = "\(base)/\(name)"
            do {
                try makeFolder(folder)
                later += try part(folder)
            } catch { log("\(name) stopped: \(error)") }
        }
        log("waiting \(options.wait) s, then reading the same values again")
        sleep(UInt32(options.wait))
        for check in later { do { try check() } catch { log("second reading stopped: \(error)") } }
    }

    private func renames(_ folder: String) throws -> [() throws -> Void] {
        try makeFile("\(folder)/new", "new")
        try makeFile("\(folder)/old", "old")
        log("rename over existing: \(outcome(rename("\(folder)/new", "\(folder)/old"))), content now \(try contents("\(folder)/old")), source gone \(access("\(folder)/new", F_OK) != 0)")

        try makeFile("\(folder)/new2", "new")
        try makeFile("\(folder)/open", "old")
        let reader = try check(open("\(folder)/open", O_RDONLY), "open")
        log("rename over a file this Mac holds open: \(outcome(rename("\(folder)/new2", "\(folder)/open")))")
        close(reader)

        try makeFile("\(folder)/x1", "x1")
        try makeFile("\(folder)/x2", "x2")
        log("RENAME_EXCL onto existing: \(outcome(renamex_np("\(folder)/x1", "\(folder)/x2", UInt32(RENAME_EXCL)))), target content \(try contents("\(folder)/x2"))")
        log("RENAME_EXCL onto free name: \(outcome(renamex_np("\(folder)/x1", "\(folder)/x3", UInt32(RENAME_EXCL))))")
        log("RENAME_SWAP: \(outcome(renamex_np("\(folder)/x2", "\(folder)/x3", UInt32(RENAME_SWAP))))")

        try makeFile("\(folder)/l1", "l1")
        log("hard link to a free name: \(outcome(link("\(folder)/l1", "\(folder)/l2")))")
        log("hard link onto existing: \(outcome(link("\(folder)/l1", "\(folder)/x2")))")

        var winners: [Int: Int] = [:]
        for round in 0..<30 {
            for side in 0..<4 { try makeFile("\(folder)/race\(round)-\(side)") }
            let won = onThreads(4) { side in
                renamex_np("\(folder)/race\(round)-\(side)", "\(folder)/race\(round)", UInt32(RENAME_EXCL)) == 0
            }.count { $0 }
            winners[won, default: 0] += 1
        }
        log("RENAME_EXCL race, 4 threads for one name, 30 rounds, winners per round: \(winners.sorted { $0.key < $1.key }.map { "\($0.key) winner(s) in \($0.value) rounds" }.joined(separator: ", "))")

        try makeFolder("\(folder)/full")
        try makeFile("\(folder)/full/file")
        try makeFolder("\(folder)/other")
        log("rename folder with contents to free name: \(outcome(rename("\(folder)/full", "\(folder)/moved")))")
        log("rename folder over empty folder: \(outcome(rename("\(folder)/moved", "\(folder)/other")))")
        return []
    }

    private func exclusiveCreate(_ folder: String) throws -> [() throws -> Void] {
        try makeFile("\(folder)/a")
        log("O_EXCL on existing file: \(createOutcome(Array("\(folder)/a".utf8CString)))")
        var winners: [Int: Int] = [:]
        for round in 0..<30 {
            let won = onThreads(4) { _ in
                let fd = open("\(folder)/race\(round)", O_WRONLY | O_CREAT | O_EXCL, 0o644)
                if fd >= 0 { close(fd) }
                return fd >= 0
            }.count { $0 }
            winners[won, default: 0] += 1
        }
        log("O_EXCL race, 4 threads for one name, 30 rounds: \(winners.sorted { $0.key < $1.key }.map { "\($0.key) winner(s) in \($0.value) rounds" }.joined(separator: ", "))")
        return []
    }

    private func timePrecision(_ folder: String) throws -> [() throws -> Void] {
        let base: Int64 = 1_700_000_000_000_000_000
        let wanted: [(String, Int64)] = [
            ("123456789 ns", base + 123_456_789), ("999999999 ns", base + 999_999_999), ("1 ns", base + 1), ("whole second", base),
            ("year 1975", 157_766_400_123_456_700), ("year 1965", -157_766_400_000_000_000),
            ("year 2040", 2_208_988_800_123_456_700), ("year 2110", 4_417_977_600_123_456_700),
        ]
        for (index, item) in wanted.enumerated() {
            let fd = try check(open("\(folder)/\(index)", O_WRONLY | O_CREAT | O_EXCL, 0o644), "open")
            _ = write(fd, "x", 1)
            close(fd)
            if utimensat(AT_FDCWD, "\(folder)/\(index)", times(item.1), 0) != 0 { log("setting time \(item.0): \(CallError.last("utimensat"))") }
        }
        let read = { (when: String) in
            for (index, item) in wanted.enumerated() {
                let actual = modificationTime(try info("\(folder)/\(index)"))
                log("mtime \(item.0), \(when): difference \(actual - item.1) ns")
            }
        }
        try read("at once")
        return [{ try read("after pause") }]
    }

    private func unicodeNames(_ folder: String) throws -> [() throws -> Void] {
        let composed: [UInt8] = [0xC3, 0xA9], decomposed: [UInt8] = [0x65, 0xCC, 0x81]
        var later: [() throws -> Void] = []
        for (label, first, second) in [("NFC", composed, decomposed), ("NFD", decomposed, composed)] {
            let sub = "\(folder)/\(label)"
            try makeFolder(sub)
            let fd = try check(open(join(sub, first), O_WRONLY | O_CREAT | O_EXCL, 0o644), "open \(label)")
            close(fd)
            log("\(label) created, listing returns \(hex(try list(sub)))")
            log("\(label) created, other spelling found by lookup: \(access(join(sub, second), F_OK) == 0)")
            log("\(label) created, other spelling opened: \(outcome(access(join(sub, second), R_OK)))")
            log("\(label) created, O_EXCL create of other spelling: \(createOutcome(join(sub, second)))")
            log("\(label) then other spelling, listing returns \(hex(try list(sub)))")
            later.append { log("\(label) folder after pause, listing returns \(hex(try list(sub)))") }
        }
        return later
    }

    private func caseNames(_ folder: String) throws -> [() throws -> Void] {
        try makeFile("\(folder)/Name.txt", "upper")
        log("other case found by lookup: \(access("\(folder)/name.txt", F_OK) == 0)")
        log("O_EXCL create of other case: \(createOutcome(Array("\(folder)/name.txt".utf8CString)))")
        log("rename that only changes case: \(outcome(rename("\(folder)/Name.txt", "\(folder)/NAME.txt")))")
        log("listing after case changes: \(try list(folder).map { String(decoding: $0.name, as: UTF8.self) })")
        return []
    }

    private func specialNames(_ folder: String) throws -> [() throws -> Void] {
        let names = [
            "a:b", "a?b", "a*b", "a<b", "a>b", "a|b", "a\"b", "a\\b", "dot.", "dots..", "space ", " lead", ".hidden", "CON", "aux.txt",
            "a\nb", "a\tb", "a\u{1}b", "emoji \u{1F600}", "Icon\r", "~$doc", "%41", "\u{F022}", "\u{F028}", "..x",
            String(repeating: "n", count: 255), String(repeating: "\u{3042}", count: 85), String(repeating: "\u{3042}", count: 86), String(repeating: "e\u{301}", count: 85), String(repeating: "\u{E9}", count: 127), String(repeating: "\u{3042}", count: 200),
        ]
        var created: Set<[UInt8]> = []
        for name in names {
            let bytes = Array(name.utf8)
            let fd = open(join(folder, bytes), O_WRONLY | O_CREAT | O_EXCL, 0o644)
            let result = outcome(fd)
            if fd >= 0 { close(fd); created.insert(bytes) }
            let label = bytes.count > 40 ? "\(name.count) characters, \(bytes.count) bytes" : name.debugDescription
            let listed = try list(folder).contains { $0.name == bytes }
            log("name \(label): create \(result), listed with the same bytes \(listed), found by lookup \(access(join(folder, bytes), F_OK) == 0)")
        }
        let known = created
        return [{
            let listed = Set(try list(folder).map(\.name))
            log("special names after pause: \(known.count) created, missing \(known.subtracting(listed).map(show)), unexpected \(listed.subtracting(known).map(show))")
        }]
    }

    private func links(_ folder: String) throws -> [() throws -> Void] {
        try makeFile("\(folder)/target", "target")
        try makeFolder("\(folder)/dir")
        let targets = [("relative", "target"), ("absolute", "/private/var/empty"), ("dangling", "does/not/exist"), ("folder", "dir"), ("parent", "../links/target"), ("unicode", "e\u{301}:x")]
        for (name, target) in targets { log("symlink \(name): \(outcome(symlink(target, "\(folder)/\(name)")))") }
        let read = { (when: String) in
            for (name, target) in targets {
                var buffer = [UInt8](repeating: 0, count: 1024)
                let count = buffer.withUnsafeMutableBytes { readlink("\(folder)/\(name)", $0.baseAddress!, $0.count) }
                let isLink = ((try? info("\(folder)/\(name)"))?.st_mode ?? 0) & S_IFMT == S_IFLNK
                log("symlink \(name), \(when): is a link \(isLink), target \(count < 0 ? "\(CallError.last("readlink"))" : Array(buffer[..<count]) == Array(target.utf8) ? "unchanged" : String(decoding: buffer[..<count], as: UTF8.self))")
            }
        }
        read("at once")
        let types = Dictionary(try list(folder).map { (String(decoding: $0.name, as: UTF8.self), $0.type) }, uniquingKeysWith: { a, _ in a })
        log("entry type in listing (link is \(DT_LNK), file \(DT_REG), folder \(DT_DIR), unknown \(DT_UNKNOWN)): \(targets.map { "\($0.0) \(types[$0.0].map { "\($0)" } ?? "missing")" }.joined(separator: ", "))")
        log("reading through relative link: \((try? contents("\(folder)/relative")) ?? "failed")")
        let time = times(1_700_000_000_123_456_700)
        let result = outcome(utimensat(AT_FDCWD, "\(folder)/relative", time, AT_SYMLINK_NOFOLLOW))
        log("setting the time of a link itself: \(result), stored exactly \(modificationTime(try info("\(folder)/relative")) == 1_700_000_000_123_456_700)")
        return [{ read("after pause") }]
    }

    private func extendedAttributes(_ folder: String) throws -> [() throws -> Void] {
        let path = "\(folder)/file"
        try makeFile(path)
        let time: Int64 = 1_700_000_000_123_456_700
        try check(utimensat(AT_FDCWD, path, times(time), 0), "utimensat")
        var finder = [UInt8](repeating: 0, count: 32)
        finder[9] = 0x0C
        let values: [(String, [UInt8])] = [
            ("org.glider.small", Array("value".utf8)), ("org.glider.empty", []), ("org.glider.4k", [UInt8](repeating: 1, count: 4096)),
            ("org.glider.64k", [UInt8](repeating: 2, count: 65536)), ("org.glider.200k", [UInt8](repeating: 3, count: 200_000)),
            ("com.apple.metadata:_kMDItemUserTags", Array("bplist-test".utf8)), ("com.apple.FinderInfo", finder),
            ("com.apple.ResourceFork", [UInt8](repeating: 4, count: 10_000)),
            ("org.glider.with:colon and space", Array("value".utf8)),
        ]
        for (name, value) in values {
            var status: Int32 = 0
            let cost = milliseconds { status = setxattr(path, name, value, value.count, 0, XATTR_NOFOLLOW) }
            log("xattr \(name) \(value.count) bytes: set \(outcome(status)) in \(format(cost)) ms, mtime kept \(modificationTime(try info(path)) == time)")
            try check(utimensat(AT_FDCWD, path, times(time), 0), "utimensat")
        }
        log("mtime as set again after the xattrs: \(modificationTime(try info(path)) == time)")
        let read = { (when: String) in
            for (name, value) in values {
                var buffer = [UInt8](repeating: 0, count: 300_000)
                let count = getxattr(path, name, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
                log("xattr \(name), \(when): \(count < 0 ? "\(CallError.last("getxattr"))" : Array(buffer[..<count]) == value ? "identical" : "different, \(count) bytes")")
            }
            log("files listed next to it, \(when): \(try list(folder).map { show($0.name) })")
        }
        try read("at once")
        log("xattrs kept after rename: \(rename(path, path + "2") == 0 && getxattr(path + "2", "org.glider.small", nil, 0, 0, 0) == 5)")
        _ = rename(path + "2", path)
        return [{
            log("mtime as set again after the xattrs, after pause: \(modificationTime(try info(path)) == time)")
            try read("after pause")
        }]
    }

    private func inodes(_ folder: String) throws -> [() throws -> Void] {
        let count = 50
        var atCreation: [UInt64] = []
        for index in 0..<count { atCreation.append(try makeFile("\(folder)/\(index)").st_ino) }
        let created = atCreation
        let compare = { (when: String, prefix: String) in
            let current = try (0..<count).map { try info("\(folder)/\(prefix)\($0)").st_ino }
            let listed = Dictionary(try list(folder).map { ($0.name, $0.inode) }, uniquingKeysWith: { a, _ in a })
            let same = zip(created, current).count { $0 == $1 }
            let agree = (0..<count).count { listed[Array("\(prefix)\($0)".utf8)] == current[$0] }
            log("inode \(when): \(same) of \(count) as at creation, listing agrees for \(agree), distinct \(Set(current).count)")
        }
        try compare("after close", "")
        for index in 0..<count { try check(rename("\(folder)/\(index)", "\(folder)/m\(index)"), "rename") }
        try compare("after rename", "m")
        return [{ try compare("after pause", "m") }]
    }

    private func modes(_ folder: String) throws -> [() throws -> Void] {
        let wanted: [mode_t] = [0o600, 0o644, 0o755, 0o444, 0o777]
        for mode in wanted {
            let path = "\(folder)/\(String(mode, radix: 8))"
            try makeFile(path)
            if chmod(path, mode) != 0 { log("chmod \(String(mode, radix: 8)): \(CallError.last("chmod"))") }
        }
        let read = { (when: String) in
            let pairs = try wanted.map { mode in
                let octal = String(mode, radix: 8)
                return "\(octal) reads \(String(try info("\(folder)/\(octal)").st_mode & 0o7777, radix: 8))"
            }
            log("permissions \(when): \(pairs.joined(separator: ", "))")
        }
        try read("at once")
        log("deleting a read-only file: \(outcome(unlink("\(folder)/444")))")
        try makeFile("\(folder)/444")
        return [{ try read("after pause") }]
    }

    private func createOutcome(_ path: [CChar]) -> String {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        let result = outcome(fd)
        if fd >= 0 { close(fd) }
        return result
    }

    private func outcome(_ result: Int32) -> String {
        result < 0 ? "failed, \(String(cString: strerror(errno))) (errno \(errno))" : "ok"
    }

    private func hex(_ entries: [ListedEntry]) -> String {
        entries.map { $0.name.map { String(format: "%02X", $0) }.joined(separator: " ") }.description
    }

    private func show(_ name: [UInt8]) -> String { String(decoding: name, as: UTF8.self).debugDescription }
}
