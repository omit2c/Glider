import Darwin
import Foundation
import Synchronization

/// A failed system call, with the name of the call so results stay readable.
struct CallError: Error, CustomStringConvertible {
    let call: String
    let code: Int32
    var description: String { "\(call): \(String(cString: strerror(code))) (errno \(code))" }

    static func last(_ call: String) -> CallError { CallError(call: call, code: errno) }
}

@discardableResult
func check(_ result: Int32, _ call: String) throws(CallError) -> Int32 {
    if result < 0 { throw .last(call) }
    return result
}

final class Shared<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>
    init(_ value: Value) { storage = Mutex(value) }
    func update<R: Sendable>(_ body: (inout Value) -> R) -> R {
        storage.withLock { value in
            var copy = value
            let result = body(&copy)
            value = copy
            return result
        }
    }
    var value: Value { storage.withLock { $0 } }
}

/// Runs `body` on `count` dedicated threads and waits. File calls on a network share can block for minutes,
/// so they never run on Swift's shared concurrency threads.
func onThreads<Result: Sendable>(_ count: Int, _ body: @escaping @Sendable (Int) -> Result) -> [Result] {
    let results = Shared<[Int: Result]>([:])
    let group = DispatchGroup()
    for index in 0..<count {
        group.enter()
        let thread = Thread {
            let result = body(index)
            results.update { $0[index] = result }
            group.leave()
        }
        thread.start()
    }
    group.wait()
    let collected = results.value
    return (0..<count).map { collected[$0]! }
}

func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func milliseconds(_ body: () throws -> Void) rethrows -> Double {
    let start = now()
    try body()
    return Double(now() - start) / 1e6
}

/// Random bytes, so neither SMB nor the NAS can compress them.
final class Payload: Sendable {
    let bytes: [UInt8]

    init(count: Int = 16 << 20) {
        var bytes = [UInt8](repeating: 0, count: count)
        arc4random_buf(&bytes, count)
        self.bytes = bytes
    }

    /// Writes `count` bytes. The starting point depends on `seed`, so files differ from each other.
    func write(_ count: Int, seed: Int, to fd: Int32) throws(CallError) {
        var written = 0
        var offset = (seed &* 7919) & 0xFFFFF
        while written < count {
            let length = min(count - written, 1 << 20, bytes.count - offset)
            let result = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, length) }
            if result < 0 { throw .last("write") }
            written += result
            offset = (offset + result) % bytes.count
        }
    }
}

/// Repeatable random order, so a run can be repeated with the same `--seed`.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func info(_ path: String) throws(CallError) -> stat {
    var result = stat()
    try check(lstat(path, &result), "lstat")
    return result
}

func modificationTime(_ info: stat) -> Int64 {
    Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
}

func times(_ nanoseconds: Int64) -> [timespec] {
    var seconds = nanoseconds / 1_000_000_000
    var rest = nanoseconds % 1_000_000_000
    if rest < 0 { rest += 1_000_000_000; seconds -= 1 }
    let value = timespec(tv_sec: Int(seconds), tv_nsec: Int(rest))
    return [value, value]
}

func makeFolder(_ path: String) throws(CallError) { try check(mkdir(path, 0o755), "mkdir") }

/// Creates a file that must not exist yet and returns its status as seen through the open file.
@discardableResult
func makeFile(_ path: String, _ text: String = "x") throws(CallError) -> stat {
    let fd = try check(open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644), "open")
    defer { close(fd) }
    let bytes = Array(text.utf8)
    if write(fd, bytes, bytes.count) != bytes.count { throw .last("write") }
    var result = stat()
    try check(fstat(fd, &result), "fstat")
    return result
}

func contents(_ path: String) throws(CallError) -> String {
    let fd = try check(open(path, O_RDONLY | O_CLOEXEC), "open")
    defer { close(fd) }
    var buffer = [UInt8](repeating: 0, count: 65536)
    let count = read(fd, &buffer, buffer.count)
    if count < 0 { throw .last("read") }
    return String(decoding: buffer[..<count], as: UTF8.self)
}

struct ListedEntry {
    let name: [UInt8]
    let type: UInt8
    let inode: UInt64
}

/// Reads names as raw bytes, because Swift strings hide differences in Unicode form.
func list(_ path: String) throws(CallError) -> [ListedEntry] {
    guard let folder = opendir(path) else { throw .last("opendir") }
    defer { closedir(folder) }
    var entries: [ListedEntry] = []
    while true {
        errno = 0
        guard let entry = readdir(folder) else {
            if errno != 0 { throw .last("readdir") }
            return entries
        }
        let length = Int(entry.pointee.d_namlen)
        let offset = MemoryLayout<dirent>.offset(of: \.d_name)!
        let name = Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(entry) + offset, count: length))
        if name == [46] || name == [46, 46] { continue }
        entries.append(ListedEntry(name: name, type: entry.pointee.d_type, inode: entry.pointee.d_ino))
    }
}

/// Appends a raw name to a path without going through a Swift string.
func join(_ folder: String, _ name: [UInt8]) -> [CChar] {
    (Array(folder.utf8) + [47] + name + [0]).map { CChar(bitPattern: $0) }
}
