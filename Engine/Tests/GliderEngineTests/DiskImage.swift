import Foundation
import Synchronization

/// A small volume of its own, mounted inside a temporary folder.
final class DiskImage: Sendable {
    let mount: URL
    private let file: URL
    private let device = Mutex<String?>(nil)

    init(in folder: URL, fileSystem: String = "APFS", megabytes: Int = 20) throws {
        file = folder.appending(path: "\(UUID().uuidString).dmg")
        mount = folder.appending(path: "volume")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try Self.run(
            "/usr/bin/hdiutil", "create", "-size", "\(megabytes)m", "-fs", fileSystem, "-volname", "GliderTest", "-type", "UDIF", file.path)
        try attach()
    }
    deinit { try? detach() }

    func attach() throws {
        let output = try Self.run("/usr/bin/hdiutil", "attach", "-nobrowse", "-mountpoint", mount.path, file.path)
        device.withLock { $0 = output.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("/dev/") }.map(String.init) }
    }

    /// The volume is gone at once, whoever uses it. `hdiutil detach -force` would take ten seconds for that.
    func detach() throws {
        guard let device = device.withLock({ device in defer { device = nil }; return device }) else { return }
        try Self.run("/sbin/umount", "-f", mount.path)
        try Self.run("/usr/bin/hdiutil", "detach", device)
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: String...) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return text
    }
}
