import Foundation

/// Restores a file, a folder or a complete state. Use a new one for each restore.
///
/// First `plan` shows what would happen, then `restore` does it. Every file is read completely and compared
/// with the catalog before it goes to its place, so a damaged copy never replaces anything. Nothing the backup
/// does not know is removed. Canceling the task stops after the current files.
public final class RestoreService: Sendable {
    /// `scanning` while the target is looked at, `copying` while files are restored.
    public var progress: AsyncStream<RunProgress> { meter.stream }
    /// What has happened since the last call, step by step.
    public func takeActivity() -> [Activity] { meter.takeActivity() }

    private let location: BackupSetLocation
    private let meter = ProgressMeter()
    private let gate = PauseGate()
    private let pool = IOThreadPool(name: "Glider restore", threads: ConcurrencyLimits.small.start, setup: OffloadedItems.neverDownload)
    private let stallLimit = RunCoordinator.stallLimit

    public init(_ location: BackupSetLocation) { self.location = location }

    /// A name for a new folder, such as `Restored 2026-12-28 18.00`.
    public static func folderName(for run: Catalog.Run, timeZone: TimeZone = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.dateFormat = "yyyy-MM-dd HH.mm"
        return "Restored " + format.string(from: run.startedAt)
    }

    // MARK: Plan

    public func plan(_ selection: RestoreSelection, to target: RestoreTarget) async throws -> RestorePlan {
        let catalog = try location.openCatalog()
        var plan = try await RestorePlanner(catalog: catalog, selection: selection, target: target).plan()
        let reader = try await CopyReader(location, catalog, pool, stallLimit: stallLimit)
        plan.isCatalogOutdated = try await reader.isCatalogOutdated()
        meter.change { $0.phase = .scanning }
        plan.conflicts = try await pool.run(stallLimit: stallLimit) { [plan] job in
            for root in plan.roots where try Self.isInside(root.url, reader.store) { throw RestoreError.targetInsideBackupSet }
            return try RestorePlanner.conflicts(of: plan, checkpoint: job.checkpoint)
        }
        return plan
    }

    /// Compares files and not paths, because one folder can have several paths.
    private static func isInside(_ url: URL, _ store: DestinationStore) throws -> Bool {
        var set = stat()
        guard fstat(store.root.descriptor, &set) == 0 else { throw DestinationError.connectionLost }
        var next = url.standardizedFileURL
        // The folder itself may not exist yet, and a link could lead anywhere.
        while access(next.path.inSystemForm, F_OK) != 0, next.path != "/" { next.deleteLastPathComponent() }
        next = next.resolvingSymlinksInPath()
        while true {
            var info = stat()
            if stat(next.path.inSystemForm, &info) == 0, info.st_dev == set.st_dev, info.st_ino == set.st_ino { return true }
            if next.path == "/" { return false }
            next.deleteLastPathComponent()
        }
    }

    // MARK: Pause

    public var isPaused: Bool { gate.isPaused }

    public func pause() {
        gate.isPaused = true
        meter.change { $0.isPaused = true }
    }

    public func resume() {
        meter.change { $0.isPaused = false }
        gate.isPaused = false
    }

    // MARK: Restore

    public func restore(_ plan: RestorePlan, choices: RestoreChoices = RestoreChoices()) async -> RestoreReport {
        meter.start()
        defer { meter.stop() }
        var work: RestoreWork?, failure: (any Error)?
        do {
            // Keeps a cleanup from deleting what is still to be restored.
            let lock = try location.lockForReading()
            defer { lock.release() }
            let reader = try await CopyReader(location, location.openCatalog(), pool, stallLimit: stallLimit)
            let folders = try await pool.run(stallLimit: stallLimit) { _ in try Self.openFolders(plan) }
            meter.change {
                $0.phase = .copying
                $0.filesTotal = plan.total.files
                $0.bytesTotal = plan.total.bytes
            }
            work = RestoreWork(plan, choices, reader, folders, meter, gate)
            try await work!.run()
        } catch { failure = error }
        var report = work?.report ?? RestoreReport()
        report.wasCanceled = failure != nil && (failure is CancellationError || Task.isCancelled)
        if !report.wasCanceled { report.failure = failure }
        report.problems.sort { $0.path < $1.path }
        report.skipped.sort { $0.path < $1.path }
        report.attributeLosses.sort()
        return report
    }

    private static func openFolders(_ plan: RestorePlan) throws -> [RestoreFolder] {
        let folders = try plan.roots.map { root in
            if root.mayBeCreated { try FileManager.default.createDirectory(at: root.url, withIntermediateDirectories: true) }
            return try RestoreFolder(root.url)
        }
        // Several folders may share a volume, so this only notices when it cannot work in any case.
        for folder in folders {
            var info = statfs()
            guard fstatfs(folder.folder.descriptor, &info) == 0 else { throw folder.folder.error(errno) }
            let free = Int64(clamping: info.f_bavail) * Int64(info.f_bsize)
            guard folders.count > 1 || plan.total.bytes <= free else {
                throw RunFailure.notEnoughSpace(needed: plan.total.bytes, free: free)
            }
        }
        return folders
    }
}
