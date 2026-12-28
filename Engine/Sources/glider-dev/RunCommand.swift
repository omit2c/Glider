import Foundation
import GliderEngine

/// `glider-dev run`: one backup run with plain text output.
enum RunCommand {
    static let usage = """
               glider-dev run --preset <file> [--dry-run] [--catalogs <folder>]
        """

    private struct Options {
        var preset: URL?
        var catalogs = URL.applicationSupportDirectory.appending(path: "Glider/Catalogs")
        var isDryRun = false

        init?(_ arguments: [String]) {
            var rest = arguments[...]
            while let argument = rest.popFirst() {
                switch argument {
                case "--dry-run": isDryRun = true
                case "--preset":
                    guard let path = rest.popFirst() else { return nil }
                    preset = URL(filePath: path)
                case "--catalogs":
                    guard let path = rest.popFirst() else { return nil }
                    catalogs = URL(filePath: path, directoryHint: .isDirectory)
                default: return nil
                }
            }
        }
    }

    /// Returns the exit code: 0 for a complete run, 1 for a failed one, 2 with omissions, 3 if canceled.
    static func run(_ arguments: [String]) async throws -> Int32 {
        guard let options = Options(arguments), let file = options.preset else { GliderDev.fail(GliderDev.usage) }
        let preset = try PresetStore.read(file)
        // A dry run claims nothing, so it needs no lasting identifier.
        let macID = options.isDryRun ? "" : try macID(in: options.catalogs)
        let coordinator = RunCoordinator(
            preset: preset, profiles: RuleProfile.builtIn, catalogFolder: options.catalogs,
            writer: Writer(macID: macID, macName: Host.current().localizedName ?? "Mac"),
            save: { try PresetStore.write($0, to: file) })

        if options.isDryRun {
            show(try await coordinator.preview())
            return 0
        }
        let run = Task { await coordinator.run() }
        // Without this, Control-C would leave an open run in the catalog.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT)
        interrupt.setEventHandler { run.cancel() }
        interrupt.resume()
        for await progress in coordinator.progress { show(progress) }
        let report = await run.value
        show(report)
        return switch report.status {
        case .complete: 0
        case .omissions: 2
        case .canceled: 3
        case .failed, .running: 1
        }
    }

    private static func macID(in folder: URL) throws -> String {
        let file = folder.appending(path: "mac-id")
        if let known = try? String(contentsOf: file, encoding: .utf8), !known.isEmpty { return known }
        let new = UUID().uuidString
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try new.write(to: file, atomically: true, encoding: .utf8)
        return new
    }

    // MARK: Output

    private static func show(_ plan: ChangePlan) {
        let summary = plan.summary
        let rows = [
            ("new", summary.new), ("changed", summary.changed), ("to compare", summary.toVerify),
            ("unchanged", summary.unchanged), ("only in iCloud", summary.onlineOnly), ("removed", summary.removed),
            ("out of scope", summary.outOfScope), ("unconfirmed", summary.unconfirmed), ("blocked", summary.blocked),
        ]
        for (name, total) in rows { print("\(name): \(text(total))") }
        print("excluded: \(summary.excludedItems) items, size unknown")
        for suggestion in plan.suggestions {
            print("suggestion: \(suggestion.path) has \(suggestion.fileCount) files, \(text(suggestion.byteCount))")
        }
        for source in plan.sources {
            for item in source.unreadable {
                print("unreadable: \(source.name)\(item.path.map { "/\($0)" } ?? "") (error \(item.errno))")
            }
        }
        if !plan.isComplete { print("The scan is incomplete.") }
    }

    private static func show(_ progress: RunProgress) {
        let files = "\(progress.filesDone) of \(progress.filesTotal.map(String.init) ?? "?") files"
        let bytes = "\(text(progress.bytesDone)) of \(progress.bytesTotal.map(text) ?? "?")"
        let rate = "\(text(Int64(progress.bytesPerSecond)))/s"
        print("\(progress.phase.rawValue): \(progress.itemsFound) found, \(files), \(bytes), \(rate), \(progress.errors) errors")
        fflush(stdout)
    }

    private static func show(_ report: RunReport) {
        for omission in report.omissions { print("omitted: \(omission.item.fullPath) (\(omission.reason.code))") }
        for (item, reason) in report.skipped.sorted(by: { $0.key.fullPath < $1.key.fullPath }) {
            print("skipped: \(item.fullPath) (\(reason))")
        }
        for item in report.outOfScope { print("out of scope: \(item.fullPath)") }
        for item in report.unconfirmed { print("unconfirmed: \(item.fullPath)") }
        for (source, reason) in report.deletionBlocks { print("no deletions in \(source): \(reason)") }
        for (loss, affected) in report.metadataLosses {
            print("not kept: \(loss) of \(affected.count) items, for example \(affected.examples[0].fullPath)")
        }
        if report.losesPermissions { print("not kept: permissions, the destination does not store them") }
        print("copied: \(text(report.copied)), updated in the catalog: \(report.catalogUpdates)")
        if let failure = report.failure { print("reason: \(failure)") }
        print("status: \(report.status.rawValue)")
    }

    private static func text(_ total: ChangePlan.Total) -> String {
        "\(total.files) files, \(total.folders) folders, \(text(total.bytes))"
    }

    private static func text(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
}
