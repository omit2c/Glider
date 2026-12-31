#if DEBUG
import CryptoKit
import Foundation
import Synchronization

/// Plays iCloud for ordinary files and packages in a temporary folder, so that no test needs the real one.
///
/// An offloaded file keeps its size and time, but reads as zeros, and carries the flag that stands for
/// `SF_DATALESS` in debug builds. Its contents wait in `storage`, where another process finds them, too.
/// A package is one item. Offloaded, only its empty folder is left, as macOS does it.
package final class FakeCloud: CloudAccess {
    /// What goes wrong or takes long, by the names of the files.
    package struct Behavior: Sendable {
        /// Requested, but they never arrive by themselves.
        package var stalled: Set<String> = []
        package var failing: Set<String> = []
        /// Someone else has asked for them already.
        package var wanted: Set<String> = []
        package var notUploaded: Set<String> = []
        package var conflicting: Set<String> = []
        package var refusing: Set<String> = []
        /// The release succeeds, but nothing happens.
        package var ignoring: Set<String> = []
        /// How long macOS is not done with a file that has arrived. Released earlier, the file comes back.
        package var lingering = Duration.zero
        /// Whether `state(of:)` tells so.
        package var reportsLingering = true
        /// How far the modification time moves with a download.
        package var timeShift = 0
        /// Whether a download leads to another file identifier.
        package var replacesFiles = false
        /// Whether the app of the service is running, if it needs one. Without it, requests are lost and releases refused.
        package var isAppRunning: Bool?
        /// Whether Glider can open it.
        package var canOpenApp = true
        /// Free space on the Mac while nothing is downloaded.
        package var space: Int64 = .max
    }

    private struct State {
        var behavior = Behavior()
        var requested: [String] = []
        var openings = 0
        var released: [String] = []
        var occupied: Int64 = 0
        var arrivals: [String: ContinuousClock.Instant] = [:]
        var mostOccupied: Int64 = 0

        func isLingering(_ name: String) -> Bool { arrivals[name].map { .now < $0 + behavior.lingering } ?? false }
    }

    private let storage: URL
    private let state = Mutex(State())

    package init(storage: URL) { self.storage = storage }

    package func change(_ body: (inout Behavior) -> Void) { state.withLock { body(&$0.behavior) } }

    /// Names in the order of the calls.
    package var requested: [String] { state.withLock { $0.requested } }
    /// How often Glider has opened the app.
    package var openings: Int { state.withLock { $0.openings } }
    package var released: [String] { state.withLock { $0.released } }
    /// The most bytes that were requested and not released at the same time.
    package var mostOccupied: Int64 { state.withLock { $0.mostOccupied } }

    // MARK: Like the user or macOS

    package func offload(_ url: URL) throws {
        let path = url.path, info = try status(path)
        guard !isOffloaded(info) else { return }
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        if info.st_mode & S_IFMT == S_IFDIR { return try offloadFolder(url, info) }
        try Data(contentsOf: url).write(to: stored(url), options: .atomic)
        // The mark comes first, so nobody takes the zeros for contents.
        try check(chflags(path, info.st_flags | UInt32(UF_OPAQUE)))
        try check(truncate(path, 0))
        try check(truncate(path, info.st_size))
        try setTime(path, info.st_mtimespec)
    }

    /// Lets a file arrive, also one that stalls.
    package func deliver(_ url: URL) throws {
        let path = url.path, behavior = state.withLock { $0.behavior }
        var info = try status(path)
        guard isOffloaded(info) else { return }
        if info.st_mode & S_IFMT == S_IFDIR { return try deliverFolder(url, info, behavior) }
        let contents = try Data(contentsOf: stored(url)), replacement = path + ".arriving"
        let target = behavior.replacesFiles ? replacement : path
        let file = open(target, O_WRONLY | O_CREAT, info.st_mode & 0o777)
        try check(file)
        let count = contents.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
        close(file)
        try check(count == contents.count ? 0 : -1)
        info.st_mtimespec.tv_nsec += behavior.timeShift
        try setTime(target, info.st_mtimespec)
        if behavior.replacesFiles { try check(rename(replacement, path)) }
        try check(chflags(path, info.st_flags & ~UInt32(UF_OPAQUE)))
        state.withLock { $0.arrivals[url.lastPathComponent] = .now }
    }

    package func isOffloaded(_ url: URL) throws -> Bool { try isOffloaded(status(url.path)) }

    // MARK: Like macOS for Glider

    package func state(of url: URL) throws -> CloudState {
        let name = url.lastPathComponent
        return state.withLock {
            CloudState(
                isUploaded: !$0.behavior.notUploaded.contains(name), isDownloading: $0.behavior.wanted.contains(name) || $0.behavior.reportsLingering && $0.isLingering(name),
                hasConflict: $0.behavior.conflicting.contains(name))
        }
    }

    package func requestDownload(of url: URL) throws {
        let name = url.lastPathComponent, size = try size(of: url)
        let behavior = state.withLock { state in
            state.requested.append(name)
            if !state.behavior.failing.contains(name) {
                state.occupied += size
                state.mostOccupied = max(state.mostOccupied, state.occupied)
            }
            return state.behavior
        }
        if behavior.failing.contains(name) { throw CocoaError(.ubiquitousFileUnavailable) }
        if !behavior.stalled.contains(name), behavior.isAppRunning != false { try deliver(url) }
    }

    package func release(_ url: URL) throws {
        let name = url.lastPathComponent, behavior = state.withLock { $0.behavior }
        if behavior.refusing.contains(name) || behavior.isAppRunning == false {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: NSError(domain: "NSFileProviderErrorDomain", code: -2008)])
        }
        let size = try size(of: url)
        state.withLock {
            $0.released.append(name)
            if !behavior.ignoring.contains(name) { $0.occupied = max(0, $0.occupied - size) }
        }
        let comesBack = state.withLock { $0.isLingering(name) }
        if !behavior.ignoring.contains(name) { try offload(url) }
        if comesBack { try deliver(url) }
    }

    package func isAppRunning(for service: CloudService) -> Bool? { service == .iCloud ? nil : state.withLock { $0.behavior.isAppRunning } }

    package func openApp(for service: CloudService, visibly: Bool) {
        state.withLock {
            $0.openings += 1
            if $0.behavior.canOpenApp { $0.behavior.isAppRunning = true }
        }
    }

    package func freeSpace(at url: URL) throws -> Int64 { state.withLock { $0.behavior.space - $0.occupied } }

    // MARK: Packages

    /// The folder is another one afterwards, with the same time.
    private func offloadFolder(_ url: URL, _ info: stat) throws {
        let parent = url.deletingLastPathComponent().path, around = try status(parent)
        try? FileManager.default.removeItem(at: stored(url))
        try FileManager.default.moveItem(at: url, to: stored(url))
        try check(mkdir(url.path, info.st_mode & 0o777))
        try setTime(url.path, info.st_mtimespec)
        try check(chflags(url.path, info.st_flags | UInt32(UF_OPAQUE)))
        try setTime(parent, around.st_mtimespec)
    }

    /// Everything in it is new, and its times have lost what is below a second. The folder keeps its own.
    private func deliverFolder(_ url: URL, _ info: stat, _ behavior: Behavior) throws {
        let parent = url.deletingLastPathComponent().path, around = try status(parent)
        let arriving = storage.appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: stored(url), to: arriving)
        for name in try FileManager.default.subpathsOfDirectory(atPath: arriving.path).sorted().reversed() {
            let path = arriving.path + "/" + name
            try setTime(path, timespec(tv_sec: status(path).st_mtimespec.tv_sec, tv_nsec: 0))
        }
        var time = info.st_mtimespec
        time.tv_nsec += behavior.timeShift
        try setTime(arriving.path, time)
        try check(rename(arriving.path, url.path))
        try setTime(parent, around.st_mtimespec)
        state.withLock { $0.arrivals[url.lastPathComponent] = .now }
    }

    private func size(of url: URL) throws -> Int64 {
        let info = try status(url.path)
        guard info.st_mode & S_IFMT == S_IFDIR else { return Int64(info.st_size) }
        let folder = isOffloaded(info) ? stored(url) : url
        return try FileManager.default.subpathsOfDirectory(atPath: folder.path).reduce(0) { total, name in
            let info = try status(folder.path + "/" + name)
            return total + (info.st_mode & S_IFMT == S_IFREG ? Int64(info.st_size) : 0)
        }
    }

    // MARK: Files

    private func stored(_ url: URL) -> URL {
        storage.appending(path: SHA256.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined())
    }

    private func isOffloaded(_ info: stat) -> Bool { info.st_flags & UInt32(UF_OPAQUE) != 0 }

    private func status(_ path: String) throws -> stat {
        var info = stat()
        try check(lstat(path, &info))
        return info
    }

    private func setTime(_ path: String, _ time: timespec) throws {
        try check(utimensat(AT_FDCWD, path, [time, time], AT_SYMLINK_NOFOLLOW))
    }

    private func check(_ result: Int32) throws {
        if result < 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
#endif
