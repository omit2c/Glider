import Foundation

/// One backup run of one preset. Canceling the task that calls `run` stops it in a controlled way.
///
/// So far a run only adds new files, folders and links. It reports everything else as omitted.
public final class RunCoordinator: Sendable {
    /// Ends together with the run. Always holds only the newest value, so reading slowly is fine.
    public var progress: AsyncStream<RunProgress> { meter.stream }

    private let preset: Preset
    private let matcher: RuleMatcher
    private let catalogFolder: URL
    private let writer: Writer
    private let retryDelays: [Duration]
    private let save: @Sendable (Preset) throws -> Void
    private let hook: @Sendable (RunPoint) throws -> Void
    private let meter = ProgressMeter()
    /// For everything besides copying, such as flushing while the workers continue.
    private let control = IOThreadPool(name: "Glider control", threads: 1, setup: OffloadedItems.neverDownload)

    /// Generous, because a single call may have to wait until a slow server has written its cache.
    private static let stallLimit = Duration.seconds(600)

    /// - `catalogFolder` has to be on a local disk. It holds one catalog per backup set.
    /// - `save` has to store the preset for good. The first run calls it with the place and the
    ///   identifier of the new backup set before it copies anything.
    public convenience init(
        preset: Preset, profiles: [RuleProfile], catalogFolder: URL, writer: Writer,
        retryDelays: [Duration] = [.seconds(1), .seconds(5), .seconds(15)],
        save: @escaping @Sendable (Preset) throws -> Void
    ) {
        self.init(
            preset: preset, profiles: profiles, catalogFolder: catalogFolder, writer: writer, retryDelays: retryDelays,
            save: save, hook: { _ in })
    }

    init(
        preset: Preset, profiles: [RuleProfile], catalogFolder: URL, writer: Writer, retryDelays: [Duration],
        save: @escaping @Sendable (Preset) throws -> Void, hook: @escaping @Sendable (RunPoint) throws -> Void
    ) {
        self.preset = preset
        matcher = preset.matcher(profiles: profiles)
        self.catalogFolder = catalogFolder
        self.writer = writer
        self.retryDelays = retryDelays
        self.save = save
        self.hook = hook
    }

    // MARK: Preview

    /// Compares source and catalog like a run would, and checks the destination. Writes nothing.
    public func preview() async throws -> ChangePlan {
        let places = try await locate()
        try await onControl { [preset] in
            if let id = preset.backupSetID {
                _ = try DestinationStore.open(at: places.destination, expecting: id, avoiding: places.sourceURLs)
            } else if let found = try DestinationStore.find(at: places.destination, avoiding: places.sourceURLs) {
                throw DestinationError.alreadyABackupSet(found.id)
            }
        }
        var known = places.sources.map { KnownSource(name: $0.scan.name) }
        if let catalog = try existingCatalog() {
            for (index, source) in places.sources.enumerated() {
                known[index] = try await KnownSource(
                    name: source.scan.name, volumeID: source.identity?.volumeID, rootID: source.identity?.rootID, in: catalog)
            }
        }
        return try await plan(places, known)
    }

    // MARK: Run

    /// Call this once.
    public func run() async -> RunReport {
        meter.start()
        defer { meter.stop() }
        var ledger: RunLedger?
        var store: DestinationStore?
        var failure: (any Error)?
        do {
            let places = try await locate()
            // Known before the destination is, so that a missing destination is recorded, too.
            if let catalog = try existingCatalog() { ledger = try await RunLedger(catalog: catalog, meter: meter) }
            let opened = try await openStore(places)
            store = opened
            if ledger == nil {
                ledger = try await RunLedger(catalog: Catalog(at: catalogFile(opened.backupSet.id)), meter: meter)
            }
            try await copy(places, to: opened, ledger!)
        } catch {
            // A canceled call that does not return in time is given up like a hung one.
            failure = Task.isCancelled && error is IOThreadPoolError ? CancellationError() : error
        }
        meter.change { $0.phase = .finishing }

        guard let ledger else {
            var report = RunReport()
            report.status = failure is CancellationError ? .canceled : .failed
            report.failure = report.status == .failed ? failure : nil
            return report
        }
        // In a task of its own, because the end must not be cut short by a cancellation.
        return await Task { [failure, store] in
            var report = await ledger.finish(after: failure)
            report.losesPermissions = store?.losesPermissions ?? false
            if let store, report.failure.map(RunLedger.isDestinationLost) != true {
                // Nothing depends on this. The next run of this Mac takes over what is left.
                try? await onControl { try store.clearStaging(of: ledger.run.folderName) }
                try? await onControl { try store.releaseClaim() }
            }
            return report
        }.value
    }

    private func copy(_ places: RunPlaces, to store: DestinationStore, _ ledger: RunLedger) async throws {
        try await onControl { [writer] in _ = try store.claim(as: writer) }
        await ledger.connect { [self] in
            try await onControl {
                try store.confirmClaim()
                try store.flush()
            }
        }
        var sources: [CopyPhase.Source] = []
        for source in places.sources { try await sources.append(.init(scan: source.scan, known: ledger.register(source))) }

        let plan = try await plan(places, sources.map(\.known))
        await ledger.note(plan)
        let needed = plan.sources.flatMap(\.items).filter { $0.isPlainlyNew && !$0.needsDownload }.reduce(0) { $0 + $1.contentSize }
        let free = try await onControl { try store.freeSpace() }
        guard needed <= free else { throw RunFailure.notEnoughSpace(needed: needed, free: free) }

        func pool(_ name: String, _ threads: Int) -> IOThreadPool {
            IOThreadPool(name: name, threads: min(threads, 32), setup: OffloadedItems.neverDownload)
        }
        let phase = CopyPhase(
            store: store, ledger: ledger, meter: meter, matcher: matcher, cloudMode: preset.cloudMode,
            smallFiles: pool("Glider copy", preset.concurrency.smallCopies ?? ConcurrencyLimits.small.start),
            largeFiles: pool("Glider copy large", preset.concurrency.largeCopies ?? ConcurrencyLimits.large.start),
            stallLimit: Self.stallLimit, retryDelays: retryDelays, hook: hook)
        try await phase.run(plan, of: sources)
    }

    // MARK: Parts

    private func onControl<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await control.run(stallLimit: Self.stallLimit) { _ in try work() }
    }

    private func locate() async throws -> RunPlaces { try await onControl { [preset] in try RunPlaces(preset) } }

    private func catalogFile(_ id: UUID) -> URL { catalogFolder.appending(path: "\(id.uuidString).sqlite") }

    /// Returns nothing before the first run. An empty catalog in place of a lost one would take every
    /// file at the destination for a stranger.
    private func existingCatalog() throws -> Catalog? {
        guard let id = preset.backupSetID else { return nil }
        guard FileManager.default.fileExists(atPath: catalogFile(id).path) else { throw RunFailure.missingCatalog }
        return try Catalog(at: catalogFile(id))
    }

    private func openStore(_ places: RunPlaces) async throws -> DestinationStore {
        try await onControl { [self] in
            if let id = preset.backupSetID {
                return try DestinationStore.open(at: places.destination, expecting: id, avoiding: places.sourceURLs)
            }
            // First what can fail on this Mac, so that no backup set is left without a preset.
            try FileManager.default.createDirectory(at: catalogFolder, withIntermediateDirectories: true)
            let store = try DestinationStore.create(at: places.destination, avoiding: places.sourceURLs)
            _ = try Catalog(at: catalogFile(store.backupSet.id))
            var preset = preset
            preset.destinationVolume = places.destination.volume
            preset.destinationSubfolder = places.destination.subfolder.description
            preset.backupSetID = store.backupSet.id
            try save(preset)
            return store
        }
    }

    private func plan(_ places: RunPlaces, _ known: [KnownSource]) async throws -> ChangePlan {
        meter.change { $0.phase = .scanning }
        var planner = ChangePlanner(sources: known, matcher: matcher, cloudMode: preset.cloudMode)
        for source in places.sources where source.identity == nil {
            planner.add(.unreadable(source.scan.name, errno: source.errno))
        }
        let scanner = SourceScanner(
            sources: places.sources.filter { $0.identity != nil }.map(\.scan), matcher: matcher,
            thresholds: preset.suggestions, prepareThread: OffloadedItems.allowListing)
        for await event in scanner.scan() {
            if case .entry = event { meter.change { $0.itemsFound += 1 } }
            planner.add(event)
        }
        try Task.checkCancellation()
        return planner.finish()
    }
}
