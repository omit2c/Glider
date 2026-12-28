import Foundation

/// The ways a backup could touch a file's contents. Each call reports what the system returned.
enum FileCalls {
    struct Outcome: Sendable {
        var text: String
        var gotContent: Bool
    }

    static func open(_ path: String) -> Outcome {
        withFile(path) { _ in Outcome(text: "open: ok", gotContent: false) }
    }

    static func read(_ path: String, expecting head: Data) -> Outcome {
        withFile(path) { file in
            var buffer = [UInt8](repeating: 0, count: head.count)
            return outcome("read", Darwin.read(file, &buffer, buffer.count), buffer, head)
        }
    }

    static func pread(_ path: String, expecting head: Data) -> Outcome {
        withFile(path) { file in
            var buffer = [UInt8](repeating: 0, count: head.count)
            return outcome("pread", Darwin.pread(file, &buffer, buffer.count, 0), buffer, head)
        }
    }

    static func mmap(_ path: String, length: Int) -> Outcome {
        withFile(path) { file in
            guard let memory = Darwin.mmap(nil, length, PROT_READ, MAP_PRIVATE, file, 0), memory != MAP_FAILED else {
                return Outcome(text: "open: ok, mmap: \(errnoText(errno))", gotContent: false)
            }
            defer { munmap(memory, length) }
            let code = touch(memory)
            return Outcome(
                text: "open: ok, mmap: ok, first page: " + (code == 0 ? "readable" : "\(errnoText(code)), direct access would crash with SIGBUS"),
                gotContent: code == 0)
        }
    }

    /// Lets the kernel read the first byte. A failed page then gives EFAULT instead of a fatal signal.
    static func touch(_ memory: UnsafeRawPointer) -> Int32 {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return errno }
        defer { ends.forEach { close($0) } }
        return write(ends[1], memory, 1) == 1 ? 0 : errno
    }

    static func listAttributes(_ path: String) -> Outcome {
        do {
            let names = try listXattrs(path)
            var text = "listxattr: ok, \(names.count) names"
            if let first = names.first {
                do { text += ", getxattr: ok, \(try readXattr(path, first).count) bytes" } catch { text += ", " + describe(error) }
            }
            return Outcome(text: text, gotContent: false)
        } catch {
            return Outcome(text: describe(error), gotContent: false)
        }
    }

    static func copy(_ path: String, to target: String, flags: Int32) -> Outcome {
        let status = copyfile(path, target, nil, copyfile_flags_t(flags))
        let code = errno
        var text = status == 0 ? "copyfile: ok" : "copyfile: returned \(status), \(errnoText(code))"
        var gotContent = false
        if let copy = try? lstatFile(target) {
            text += ", copy has size \(copy.st_size), blocks \(copy.st_blocks), dataless \(isDataless(copy))"
            gotContent = status == 0 && !isDataless(copy) && copy.st_size > 0
        } else {
            text += ", no copy created"
        }
        return Outcome(text: text, gotContent: gotContent)
    }

    private static func withFile(_ path: String, _ body: (Int32) -> Outcome) -> Outcome {
        let file = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard file >= 0 else { return Outcome(text: "open: \(errnoText(errno))", gotContent: false) }
        defer { close(file) }
        return body(file)
    }

    private static func outcome(_ call: String, _ count: Int, _ buffer: [UInt8], _ head: Data) -> Outcome {
        guard count >= 0 else { return Outcome(text: "open: ok, \(call): \(errnoText(errno))", gotContent: false) }
        let matches = count == head.count && Data(buffer) == head
        return Outcome(text: "open: ok, \(call): \(count) bytes, matches original: \(matches)", gotContent: count > 0)
    }
}

/// What listing a folder returned, without opening any file.
struct Listing: Sendable {
    var files = 0
    var datalessFiles = 0
    var folders = 0
    var errors: [String] = []

    var text: String {
        "files \(files), of these dataless \(datalessFiles), folders \(folders), errors [\(errors.joined(separator: "; "))]"
    }

    /// Walks the tree with fts and calls lstat on every entry, like the planned scan.
    static func walk(_ path: String) throws -> Listing {
        guard let root = strdup(path) else { throw ProbeError.posix("strdup", errno) }
        defer { free(root) }
        var roots: [UnsafeMutablePointer<CChar>?] = [root, nil]
        // Without FTS_NOCHDIR, fts would change the working folder of the whole process.
        guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw ProbeError.posix("fts_open", errno) }
        defer { fts_close(tree) }
        var listing = Listing()
        while true {
            errno = 0
            guard let entry = fts_read(tree) else {
                if errno != 0 { listing.errors.append("fts_read: \(errnoText(errno))") }
                return listing
            }
            switch Int32(entry.pointee.fts_info) {
            case FTS_DP: continue
            case FTS_D: listing.folders += 1
            case FTS_DNR: listing.errors.append("folder not readable: \(errnoText(entry.pointee.fts_errno))")
            case FTS_ERR, FTS_NS: listing.errors.append("entry failed: \(errnoText(entry.pointee.fts_errno))")
            default:
                listing.files += 1
                var info = stat()
                if lstat(entry.pointee.fts_path, &info) != 0 {
                    listing.errors.append("lstat: \(errnoText(errno))")
                } else if isDataless(info) {
                    listing.datalessFiles += 1
                }
            }
        }
    }

    /// Reads one level with opendir and readdir and returns the names, or the call that failed.
    static func names(_ path: String) throws -> [String] {
        guard let folder = opendir(path) else { throw ProbeError.posix("opendir", errno) }
        defer { closedir(folder) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(folder) else {
                if errno != 0 { throw ProbeError.posix("readdir", errno) }
                return names
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }
}
