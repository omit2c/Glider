import Foundation

/// Deletes copies that are not needed any more. Use a new one for each cleanup.
///
/// Show the `plan` before the first cleanup, before retention gets shorter, and always for `excludedFiles`,
/// `excludedPhotos` and `deletedFiles`. Then `run` deletes what is in it, except for what has become needed since. A cleanup never
/// runs next to a backup, a restore or an integrity check of the same set.
///
/// Call it with `retention` after every backup, also after one with omissions. The plan says if old states
/// have to wait, but what an interrupted cleanup has left behind goes in any case.
public final class CleanupService: Sendable {
    /// `finishing` while the catalog is prepared, `removing` while copies are deleted.
    public var progress: AsyncStream<RunProgress> { meter.stream }
    /// What has happened since the last call, step by step.
    public func takeActivity() -> [Activity] { meter.takeActivity() }

    private let location: BackupSetLocation
    private let writer: Writer
    private let stallLimit: Duration
    private let hook: @Sendable (RunPoint) throws -> Void
    private let meter = ProgressMeter()
    private let pool = IOThreadPool(name: "Glider cleanup", threads: ConcurrencyLimits.small.start)

    public convenience init(_ location: BackupSetLocation, writer: Writer) {
        self.init(location, writer: writer, hook: { _ in })
    }

    package init(
        _ location: BackupSetLocation, writer: Writer, stallLimit: Duration = RunCoordinator.stallLimit,
        hook: @escaping @Sendable (RunPoint) throws -> Void
    ) {
        self.location = location
        self.writer = writer
        self.stallLimit = stallLimit
        self.hook = hook
    }

    /// Reads only the catalog, so the destination may be away.
    public func plan(_ action: CleanupAction) async throws -> CleanupPlan {
        try await CleanupPlan(action, location.openCatalog())
    }

    /// Canceling the task stops between two files. The next cleanup deletes the rest.
    public func run(_ plan: CleanupPlan) async -> CleanupReport {
        meter.start()
        defer { meter.stop() }
        meter.change { $0.phase = .finishing }
        var report = CleanupReport()
        do {
            let catalog = try location.openCatalog()
            let locks = try [location.lockForWriting(), location.lockOutReaders()]
            do {
                let store = try await pool.run(stallLimit: stallLimit) { [location, writer] _ in
                    let store = try location.openStore()
                    try store.claim(as: writer)
                    return store
                }
                do { try await clean(plan, catalog, store, locks, &report) } catch { report.failure = error }
                // In a task of its own, because a cancellation must not leave the claim behind.
                await Task { [pool, stallLimit] in
                    try? await pool.run(stallLimit: stallLimit) { _ in try store.releaseClaim() }
                }.value
            } catch { report.failure = error }
            report.leftOver = try await catalog.removals().count
            // A call that hangs may still delete a file, so it keeps the locks until it returns.
            if pool.status.hung == 0 { for lock in locks { lock.release() } }
        } catch { report.failure = report.failure ?? error }
        if Task.isCancelled, report.failure != nil {
            report.wasCanceled = true
            report.failure = nil
        }
        return report
    }

    private func clean(
        _ confirmed: CleanupPlan, _ catalog: Catalog, _ store: DestinationStore, _ locks: [RunLock], _ report: inout CleanupReport
    ) async throws {
        if let run = try await catalog.latestRun(), run.status == .running { throw CatalogError.runStillOpen(run.id) }
        try await CatalogExport.requireNewest(catalog, in: store, pool, stallLimit)
        let runs = try await catalog.runsByFolder()
        let journals = try await pool.run(stallLimit: stallLimit) { _ in try Journal.runs(in: store) }
        guard journals.allSatisfy({ runs[$0] != nil }) else { throw RunFailure.outdatedCatalog }

        // Chosen again, because a backup may have run since the user has seen the plan.
        let plan = try await CleanupPlan(confirmed.action, catalog, confirmed: confirmed)
        try Task.checkCancellation()
        if !plan.isEmpty {
            try await catalog.beginRemoval(of: plan.versions.map(\.id), dropping: plan.droppedRuns.map(\.id))
            report.droppedRuns = plan.droppedRuns
            try hook(.removalPlanned)
        }
        let removals = try await catalog.removals()
        guard !plan.isEmpty || !removals.isEmpty else { return }
        // Nothing is deleted unless this succeeds. Another Mac would still offer it.
        try await CatalogExport(
            catalog: catalog, store: store, file: location.catalogFile.appendingPathExtension("export"), control: pool,
            stallLimit: stallLimit, hook: hook
        ).publish()
        let failed = try await delete(removals, places: CopyPlaces(catalog), store, locks, &report)
        try hook(.removalDone)
        try await catalog.finishRemovals(of: removals.map(\.entry.id).filter { failed[$0] == nil })
        if let error = failed.values.first { throw error }
    }

    /// Returns the files that could not be deleted.
    private func delete(
        _ removals: [Removal], places: CopyPlaces, _ store: DestinationStore, _ locks: [RunLock], _ report: inout CleanupReport
    ) async throws -> [Catalog.Entry.ID: DestinationError] {
        var failed: [Catalog.Entry.ID: DestinationError] = [:]
        let files = removals.filter { $0.entry.version.kind != .folder && !$0.isPlaceTaken }
        meter.change {
            $0.phase = .removing
            $0.filesTotal = files.count
        }
        var folders: Set<RelativePath> = []
        for start in stride(from: 0, to: files.count, by: 256) {
            let chunk = Array(files[start..<min(start + 256, files.count)])
            // Another Mac may have taken over meanwhile.
            try await pool.run(stallLimit: stallLimit) { _ in try store.confirmClaim() }
            let results = try await concurrently(chunk) { [pool, stallLimit, meter, hook] removal in
                let path = places.fullPath(of: removal.entry), place = places.place(removal.location, path)!
                let result = try await pool.run(stallLimit: stallLimit) { job in
                    try withExtendedLifetime(locks) {
                        let result = try store.removeCopy(removal.entry.version, at: place, checkpoint: job.checkpoint)
                        try hook(.removed(path))
                        return result
                    }
                }
                meter.change { $0.filesDone += 1 }
                if case .gone = result { meter.log(.removed, path) }
                return (removal.entry, result)
            }
            for (entry, result) in results {
                switch result {
                case .gone: report.removed.add(entry)
                case .changed: report.leftAlone.append(entry)
                case .failed(let error): failed[entry.id] = error
                }
            }
        }
        for removal in removals where !removal.isPlaceTaken {
            let path = places.fullPath(of: removal.entry), place = places.place(removal.location, path)!
            let full = try store.path(place)
            if removal.entry.version.kind == .folder {
                folders.insert(full)
            } else if removal.location != .current {
                // The folder of the run, too, but not the area itself. In `Current`, the catalog knows the folders.
                folders.formUnion(full.andParents.dropFirst().filter { $0.components.count > 1 })
            }
        }
        let emptied = folders.sorted { $0.components.count > $1.components.count }
        try await pool.run(stallLimit: stallLimit) { job in
            try withExtendedLifetime(locks) {
                for folder in emptied {
                    try job.checkpoint()
                    // One that cannot be removed only takes up a name.
                    do { _ = try store.removeFolder(folder, for: .current(folder)) } catch DestinationError.failed(.some, _) {
                    } catch DestinationError.linkInPath {}
                }
                try store.flush()
            }
        }
        report.leftAlone.sort { ($0.sourceID, $0.path) < ($1.sourceID, $1.path) }
        return failed
    }
}
