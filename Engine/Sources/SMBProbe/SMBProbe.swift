import Darwin
import Foundation
import GliderEngine

public enum SMBProbe {
    /// Runs the selected checks inside `folder` and reports each result as one line of text.
    public static func run(in folder: TestFolder, arguments: [String], log: @escaping @Sendable (String) -> Void) async throws {
        let options: Options
        do { options = try Options(arguments) } catch {
            log(Options.usage)
            throw error
        }
        // One dedicated thread drives the whole run, because every call below may block.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Thread {
                continuation.resume(with: Result { try runBlocking(in: folder, options, log) })
            }.start()
        }
    }

    private static func runBlocking(in folder: TestFolder, _ options: Options, _ log: @escaping @Sendable (String) -> Void) throws {
        let run = try RunFolder(in: folder)
        log("run folder: \((run.path as NSString).lastPathComponent)")
        defer {
            let start = now()
            let result = run.remove()
            log("cleanup: \(result.deleted) files deleted in \(format(Double(now() - start) / 1e9)) s with 16 workers, \(result.problems.count) problems")
            for problem in result.problems.prefix(10) { log("cleanup problem: \(problem)") }
        }
        describeVolume(run.path, log)
        for check in options.checks {
            log("== \(check.rawValue)")
            do {
                switch check {
                case .small: try SmallFiles(run: run, options: options, log: log).measure()
                case .large: try LargeFiles(run: run, options: options, log: log).measure()
                case .operations: try Operations(run: run, options: options, log: log).measure()
                case .journal: try Journal(run: run, options: options, log: log).measure()
                case .times: try TimeOrders(run: run, options: options, log: log).measure()
                case .behavior: try Behavior(run: run, options: options, log: log).examine()
                }
            } catch {
                log("\(check.rawValue) stopped: \(error)")
            }
        }
    }

    /// Leaves out the server address and account name on purpose.
    private static func describeVolume(_ path: String, _ log: (String) -> Void) {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return }
        let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        log("volume: \(type), io size \(info.f_iosize), case sensitive \(pathconf(path, _PC_CASE_SENSITIVE)), case preserving \(pathconf(path, _PC_CASE_PRESERVING)), name max \(pathconf(path, _PC_NAME_MAX))")
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [
            .volumeSupportsExclusiveRenamingKey, .volumeSupportsSwapRenamingKey, .volumeSupportsSymbolicLinksKey,
            .volumeSupportsPersistentIDsKey, .volumeSupportsExtendedSecurityKey,
        ])
        log("reported: exclusive rename \(values?.volumeSupportsExclusiveRenaming ?? false), swap rename \(values?.volumeSupportsSwapRenaming ?? false), symbolic links \(values?.volumeSupportsSymbolicLinks ?? false), persistent IDs \(values?.volumeSupportsPersistentIDs ?? false)")
    }
}
