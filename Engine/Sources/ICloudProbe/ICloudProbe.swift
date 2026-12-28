import Foundation
import GliderEngine

public enum ICloudProbe {
    /// Runs every check inside a new subfolder of `folder` and reports each result as one line of
    /// text: check number, then RESULT, INFO or ERROR. Check 0 is preparation and cleanup.
    /// Must not run twice at the same time, because it changes a setting of the whole process.
    public static func run(in folder: TestFolder, log: @escaping @Sendable (String) -> Void) async throws {
        try await run(in: folder, timing: Timing(), log: log)
    }

    static func run(in folder: TestFolder, timing: Timing, log: @escaping @Sendable (String) -> Void) async throws {
        let report = Reporter(log: log)
        report.info(0, "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

        let runFolder: RunFolder
        do {
            runFolder = try await Blocking.run("creating the run folder", timeout: timing.call) { try RunFolder(in: folder) }
        } catch {
            report.error(0, "could not create the run folder: \(describe(error))")
            throw error
        }
        report.info(0, "run folder: \(TestFolder.requiredName)/\(runFolder.url.lastPathComponent)")

        let previous = MaterializePolicy.get(IOPOL_SCOPE_PROCESS)
        do {
            try MaterializePolicy.set(MaterializePolicy.off, IOPOL_SCOPE_PROCESS)
        } catch {
            report.error(0, "could not turn the process setting off: \(describe(error))")
        }
        report.info(0, "process setting: before \(MaterializePolicy.name(previous)), now \(MaterializePolicy.name(MaterializePolicy.get(IOPOL_SCOPE_PROCESS)))")

        // Nothing below throws, so cleanup and restoring the setting always happen.
        await Checks(folder: runFolder.url, timing: timing, report: report).runAll()

        do {
            // Emptying an offloaded folder needs its listing, so this thread allows fetching it.
            try await Blocking.run("cleanup", timeout: timing.cleanup, threadPolicy: MaterializePolicy.on) { try runFolder.remove() }
            report.result(0, "run folder removed")
        } catch {
            report.error(0, "cleanup failed, please delete \(runFolder.url.lastPathComponent) by hand: \(describe(error))")
        }
        do {
            try MaterializePolicy.restore(previous, IOPOL_SCOPE_PROCESS)
            report.result(0, "process setting restored to \(MaterializePolicy.name(MaterializePolicy.get(IOPOL_SCOPE_PROCESS)))")
        } catch {
            report.error(0, "could not restore the process setting: \(describe(error))")
        }
        try Task.checkCancellation()
    }
}

struct Timing: Sendable {
    var call = Duration.seconds(30)
    var ubiquity = Duration.seconds(20)
    var upload = Duration.seconds(180)
    var evictRetry = Duration.seconds(20)
    var evictFlag = Duration.seconds(15)
    var download = Duration.seconds(60)
    var settle = Duration.seconds(5)
    var tester = Duration.seconds(60)
    var cleanup = Duration.seconds(120)
}

/// The one folder a run may write to and delete.
struct RunFolder: Sendable {
    static let prefix = "icloud"
    let url: URL
    private let parent: String
    private let device: dev_t
    private let inode: ino_t

    init(in folder: TestFolder) throws {
        url = try folder.makeRunFolder(prefix: Self.prefix)
        parent = folder.url.path
        let info = try lstatFile(url.path)
        device = info.st_dev
        inode = info.st_ino
    }

    /// Refuses if the path no longer leads to the very folder this run created.
    func remove() throws {
        let info = try lstatFile(url.path)
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device, info.st_ino == inode,
              url.lastPathComponent.hasPrefix(Self.prefix + "-"), url.deletingLastPathComponent().path == parent
        else { throw ProbeError.failed("the run folder was replaced, nothing deleted") }
        try FileManager.default.removeItem(at: url)
    }
}
