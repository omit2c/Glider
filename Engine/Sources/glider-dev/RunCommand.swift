import Foundation
import GliderEngine
import Synchronization

/// `glider-dev run`: one backup run with plain text output.
enum RunCommand {
    static let usage = """
               glider-dev run --preset <file> [--dry-run] [--catalogs <folder>]
                     [--confirm <source>=<count>] [--accept-empty <source>] [--accept-new-folder <source>] [--accept-unclear]
        """

    private struct Options {
        var preset: URL?
        var catalogs = URL.applicationSupportDirectory.appending(path: "Glider/Catalogs")
        var isDryRun = false
        var approvals: [RelativePath: Approval] = [:]
        var acceptsUnclear = false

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
                case "--confirm":
                    guard let parts = rest.popFirst()?.split(separator: "="), parts.count == 2, let count = Int(parts[1]),
                          let source = try? RelativePath(String(parts[0])) else { return nil }
                    approvals[source, default: Approval()].affected = count
                case "--accept-empty", "--accept-new-folder":
                    guard let source = rest.popFirst().flatMap({ try? RelativePath($0) }) else { return nil }
                    let part = argument == "--accept-empty" ? \Approval.allowsEmptySource : \Approval.allowsNewFolder
                    approvals[source, default: Approval()][keyPath: part] = true
                case "--accept-unclear": acceptsUnclear = true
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
            approvals: options.approvals, acceptingUnclear: options.acceptsUnclear, patience: .init(), batchSize: batchSize, cloud: cloud,
            photos: photos, save: { try PresetStore.write($0, to: file) }, hook: stop)

        if options.isDryRun {
            let plan = try await coordinator.preview()
            show(plan)
            for source in plan.sources where coordinator.isHeld(source) { show(source.extent, heldIn: source.name) }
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

    static func macID(in folder: URL) throws -> String {
        let file = folder.appending(path: "mac-id")
        if let known = try? String(contentsOf: file, encoding: .utf8), !known.isEmpty { return known }
        let new = UUID().uuidString
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try new.write(to: file, atomically: true, encoding: .utf8)
        return new
    }

    // MARK: Interruptions for tests

    #if DEBUG
    private static let batchSize = ProcessInfo.processInfo.environment["GLIDER_BATCH"].flatMap(Int.init) ?? 256
    private static let passed = Mutex(0)
    private static let cloud: any CloudAccess =
        ProcessInfo.processInfo.environment["GLIDER_FAKE_CLOUD"].map { FakeCloud(storage: URL(filePath: $0)) } ?? ICloudAccess()

    private static let photos: (any PhotoLibrary)? =
        ProcessInfo.processInfo.environment["GLIDER_FAKE_PHOTOS"].flatMap { try? FakePhotoLibrary(file: URL(filePath: $0)) }

    /// With `GLIDER_STOP=published:3`, the process kills itself when it gets to this point the third time.
    /// That leaves everything as it is, like a crash or `kill -9`.
    static let stop: @Sendable (RunPoint) throws -> Void = {
        let parts = ProcessInfo.processInfo.environment["GLIDER_STOP"]?.split(separator: ":") ?? []
        guard parts.count == 2, let count = Int(parts[1]) else { return { _ in } }
        return { point in
            guard point.name == parts[0] else { return }
            passed.withLock { passed in
                passed += 1
                if passed == count { kill(getpid(), SIGKILL) }
            }
        }
    }()
    #else
    private static let batchSize = 256
    private static let cloud: any CloudAccess = ICloudAccess()
    private static let photos: (any PhotoLibrary)? = nil
    static let stop: @Sendable (RunPoint) throws -> Void = { _ in }
    #endif

    // MARK: Output

    private static func show(_ plan: ChangePlan) {
        let summary = plan.summary
        let rows = [
            ("new", summary.new), ("changed", summary.changed), ("moved", summary.moved), ("to compare", summary.toVerify), ("to repair", summary.toRepair),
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

    private static func show(_ extent: ChangePlan.Extent, heldIn source: RelativePath) {
        print("waiting for confirmation in \(source): \(extent.affected) of \(extent.previous.count) items would change")
        print("  removed: \(text(extent.removals)); replaced: \(text(extent.replacements)); other kind: \(text(extent.kindChanges))")
        print("  confirm with --confirm \(source)=\(extent.affected)")
    }

    private static func show(_ progress: RunProgress) {
        let files = "\(progress.filesDone) of \(progress.filesTotal.map(String.init) ?? "?") files"
        let bytes = "\(text(progress.bytesDone)) of \(progress.bytesTotal.map(text) ?? "?")"
        let rate = "\(text(Int64(progress.bytesPerSecond)))/s"
        print("\(progress.phase.rawValue): \(progress.itemsFound) found, \(files), \(bytes), \(rate), \(progress.errors) errors")
        fflush(stdout)
    }

    private static func show(_ report: RunReport) {
        for omission in report.omissions { print("omitted: \(omission.item.fullPath) (\(omission.reason.code)\(omission.isAccepted ? ", accepted" : ""))") }
        for (source, extent) in report.held { show(extent, heldIn: source) }
        for item in report.missingCopies { print("copy was missing at the destination: \(item.fullPath)") }
        for item in report.repairedCopies { print("copy was damaged and made again: \(item.fullPath)") }
        if let run = report.recovered { print("recovered run \(run)") }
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
        print("copied: \(text(report.copied)), of these replaced: \(text(report.replaced)), moved: \(text(report.moved)), deleted: \(text(report.deleted))")
        print("updated in the catalog: \(report.catalogUpdates)")
        for (item, reason) in report.keptDownloads.sorted(by: { $0.key.fullPath < $1.key.fullPath }) {
            print("downloaded and kept on this Mac: \(item.fullPath) (\(reason))")
        }
        if let photos = report.photos { print("photos: \(photos.backedUp) of \(photos.items) backed up") }
        print("downloaded from iCloud: \(text(report.downloaded)), released again: \(text(report.released))")
        if let failure = report.catalogExportFailure { print("the catalog was not copied to the destination: \(failure)") }
        if let failure = report.failure { print("reason: \(failure)") }
        print("status: \(report.status.rawValue)")
    }

    private static func text(_ total: ChangePlan.Total) -> String {
        "\(total.files) files, \(total.folders) folders, \(text(total.bytes))"
    }

    private static func text(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
}
