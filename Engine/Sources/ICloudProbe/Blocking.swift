import Foundation

enum ProbeError: Error, Equatable {
    case timedOut(String)
    case posix(String, Int32)
    case failed(String)
}

/// Access to the setting that decides whether touching an offloaded file downloads it.
enum MaterializePolicy {
    static let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    static let off = IOPOL_MATERIALIZE_DATALESS_FILES_OFF
    static let on = IOPOL_MATERIALIZE_DATALESS_FILES_ON

    static func get(_ scope: Int32) -> Int32 { getiopolicy_np(type, scope) }

    static func set(_ value: Int32, _ scope: Int32) throws {
        guard setiopolicy_np(type, scope, value) == 0 else { throw ProbeError.posix("setiopolicy_np", errno) }
    }

    /// The value read back may carry extra bits that the setter refuses.
    static func restore(_ previous: Int32, _ scope: Int32) throws {
        guard previous >= 0 else { throw ProbeError.failed("previous policy could not be read") }
        do { try set(previous, scope) } catch { try set(previous & IOPOL_MATERIALIZE_DATALESS_FILES_BASIC_MASK, scope) }
    }

    /// Changes the setting for the current thread only while `body` runs.
    static func withThread<T>(_ value: Int32?, _ body: () throws -> T) throws -> T {
        guard let value else { return try body() }
        let previous = get(IOPOL_SCOPE_THREAD)
        try set(value, IOPOL_SCOPE_THREAD)
        defer { try? restore(previous, IOPOL_SCOPE_THREAD) }
        return try body()
    }

    static func name(_ value: Int32) -> String {
        guard value >= 0 else { return "unreadable(\(value))" }
        let names = ["DEFAULT", "OFF", "ON"]
        let basic = Int(value & IOPOL_MATERIALIZE_DATALESS_FILES_BASIC_MASK)
        return "\(basic < names.count ? names[basic] : "?")(\(value))"
    }
}

enum Blocking {
    /// Runs `body` on its own thread. A system call that hangs cannot be stopped, so after the
    /// timeout the thread is abandoned and its late result is dropped.
    static func run<T: Sendable>(
        _ what: String, timeout: Duration, threadPolicy: Int32? = nil,
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            let thread = Thread {
                once.resume(Result { try MaterializePolicy.withThread(threadPolicy, body) })
            }
            thread.name = "icloud-probe \(what)"
            thread.start()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout.seconds) {
                once.resume(.failure(ProbeError.timedOut(what)))
            }
        }
    }

    private final class Once<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, any Error>?

        init(_ continuation: CheckedContinuation<T, any Error>) { self.continuation = continuation }

        func resume(_ result: Result<T, any Error>) {
            let waiting = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(with: result)
        }
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
    var text: String { String(format: "%.3f s", seconds) }
}

func errnoText(_ code: Int32) -> String {
    let names: [Int32: String] = [
        EPERM: "EPERM", ENOENT: "ENOENT", EINTR: "EINTR", EIO: "EIO", EBADF: "EBADF", EDEADLK: "EDEADLK",
        EACCES: "EACCES", EFAULT: "EFAULT", EBUSY: "EBUSY", EEXIST: "EEXIST", ENOTDIR: "ENOTDIR",
        EINVAL: "EINVAL", ENOSPC: "ENOSPC", EAGAIN: "EAGAIN", ENOTSUP: "ENOTSUP", ETIMEDOUT: "ETIMEDOUT",
        ENOATTR: "ENOATTR", ECANCELED: "ECANCELED", ESTALE: "ESTALE",
    ]
    var buffer = [CChar](repeating: 0, count: 256)
    strerror_r(code, &buffer, buffer.count)
    let message = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    return "errno \(code) \(names[code] ?? "") (\(message))"
}

/// Domains and codes only. The messages contain full paths, which must not end up in a shared log.
func describe(_ error: any Error) -> String {
    switch error {
    case ProbeError.timedOut(let what): return "timed out: \(what)"
    case ProbeError.posix(let call, let code): return "\(call): \(errnoText(code))"
    case ProbeError.failed(let text): return text
    case is CancellationError: return "cancelled"
    default: break
    }
    return errorChain(error).map { error in
        error.domain == NSPOSIXErrorDomain ? "POSIX \(errnoText(Int32(truncatingIfNeeded: error.code)))" : "\(error.domain) \(error.code)"
    }.joined(separator: " <- ")
}

func errorChain(_ error: any Error) -> [NSError] {
    var chain: [NSError] = []
    var next: NSError? = error as NSError
    while let current = next, chain.count < 6 {
        chain.append(current)
        next = (current.userInfo[NSUnderlyingErrorKey] ?? (current.userInfo[NSMultipleUnderlyingErrorsKey] as? [Any])?.first) as? NSError
    }
    return chain
}

/// True if the file is not managed by iCloud at all, so that trying again is pointless.
func isUnsupported(_ error: any Error) -> Bool {
    errorChain(error).contains {
        ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOTSUP))
            || ($0.domain == NSCocoaErrorDomain && $0.code == CocoaError.Code.featureUnsupported.rawValue)
    }
}

struct Reporter: Sendable {
    let log: @Sendable (String) -> Void

    func result(_ check: Int, _ text: String) { line(check, "RESULT", text) }
    func info(_ check: Int, _ text: String) { line(check, "INFO", text) }
    func error(_ check: Int, _ text: String) { line(check, "ERROR", text) }

    private func line(_ check: Int, _ kind: String, _ text: String) {
        log("\(check) \(kind) \(text.replacingOccurrences(of: "\n", with: " "))")
    }
}
