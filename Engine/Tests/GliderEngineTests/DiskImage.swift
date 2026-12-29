import Foundation
import Synchronization

/// A small volume of its own, mounted inside a temporary folder.
final class DiskImage: Sendable {
    let mount: URL
    private let file: URL
    /// Locked during the whole call, because a run notices a new volume before `hdiutil` returns.
    private let mounted = Mutex<(place: URL, device: String)?>(nil)

    /// With `other`, it uses the same mount point, and `attach` has to wait until that one is free.
    init(in folder: URL, fileSystem: String = "APFS", megabytes: Int = 20, inPlaceOf other: DiskImage? = nil) throws {
        file = folder.appending(path: "\(UUID().uuidString).dmg")
        mount = other?.mount ?? folder.appending(path: "volume")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        // One after the other, also across processes, because `newfs_apfs` can hang if several of them run at once.
        let lock = open(FileManager.default.temporaryDirectory.appending(path: "glider-disk-images.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        try Self.run(
            "/usr/bin/hdiutil", "create", "-size", "\(megabytes)m", "-fs", fileSystem, "-volname", "GliderTest", "-type", "UDIF", file.path)
        flock(lock, LOCK_UN)
        if other == nil { try attach() }
    }
    deinit { try? detach() }

    /// Does nothing if it is attached already.
    func attach(at place: URL? = nil) throws {
        let place = place ?? mount
        try mounted.withLock { mounted in
            guard mounted == nil else { return }
            let output = try Self.run("/usr/bin/hdiutil", "attach", "-nobrowse", "-mountpoint", place.path, file.path)
            mounted = output.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("/dev/") }.map { (place, String($0)) }
        }
    }

    /// The volume is gone at once, whoever uses it. `hdiutil detach -force` would take ten seconds for that.
    func detach() throws {
        try mounted.withLock { mounted in
            guard let (place, device) = mounted else { return }
            mounted = nil
            try Self.run("/sbin/umount", "-f", place.path, unless: { !Self.isMounted(place) })
            try Self.run("/usr/bin/hdiutil", "detach", device, unless: { !FileManager.default.fileExists(atPath: device) })
        }
    }

    private struct ToolFailure: Error { var tool: String, arguments: [String], status: Int32 }

    private static func isMounted(_ place: URL) -> Bool {
        var volume = stat(), folder = stat()
        guard lstat(place.path, &volume) == 0, lstat(place.deletingLastPathComponent().path, &folder) == 0 else { return false }
        return volume.st_dev != folder.st_dev
    }

    /// Tries again for up to ten seconds, because macOS now and then refuses to attach or detach an image while it
    /// is busy. A tool can also fail after it has done its work, so `isDone` is asked before each try.
    @discardableResult
    private static func run(_ tool: String, _ arguments: String..., unless isDone: () -> Bool = { false }) throws -> String {
        for _ in 1...20 {
            if isDone() { return "" }
            if let text = try? runOnce(tool, arguments) { return text }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return try runOnce(tool, arguments)
    }

    private static func runOnce(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ToolFailure(tool: tool, arguments: arguments, status: process.terminationStatus)
        }
        return text
    }
}
