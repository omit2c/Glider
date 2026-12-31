import Foundation
import Synchronization

/// One backup run of one preset. Canceling the task that calls `run` stops it in a controlled way.
public final class RunCoordinator: Sendable {
    /// Ends together with the run. Always holds only the newest value, so reading slowly is fine.
    public var progress: AsyncStream<RunProgress> { meter.stream }
    /// What has happened since the last call, step by step.
    public func takeActivity() -> [Activity] { meter.takeActivity() }

    /// How a run deals with trouble. Tests use shorter times.
    public struct Patience: Sendable {
        /// Waiting times before a file is tried again.
        public var retries: [Duration] = [.seconds(1), .seconds(5), .seconds(15)]
        /// Waiting times before looking for a lost destination again, about 20 minutes altogether. They
        /// start over once something was backed up again.
        public var reconnects: [Duration] = [5, 15, 30, 60, 120, 300, 300, 300].map { .seconds($0) }
        /// How long a small file may take to come from iCloud. Large ones get more.
        public var downloads = Duration.seconds(180)
        /// How long Photos may be silent before Glider gives up on a file.
        public var photos = Duration.seconds(300)
        /// Pauses for iCloud once it does not deliver any more, about 20 minutes altogether. They start over once enough
        /// files have arrived again.
        public var iCloud: [Duration] = [30, 60, 180, 300, 300, 300].map { .seconds($0) }
        /// How long the end of a run may wait for the identifiers of photos in iCloud. The next run asks for the rest.
        public var identifiers = Duration.seconds(120)
        /// How often to look whether Photos has given space back, and for how long since the last photo that fitted.
        /// Measured were between 14 and 61 minutes.
        public var spaceChecks = Duration.seconds(30)
        public var space = Duration.seconds(90 * 60)
        /// How long macOS may take to release a local copy. Measured were 0.3 to 0.6 seconds.
        public var releases = Duration.seconds(15)
        /// How long a file stays after its download before it is released. Measured was that macOS fetches it
        /// again if that takes less than 0.7 seconds, but not from 0.9 seconds on.
        public var settling = Duration.seconds(3)
        /// For the app of a service such as OneDrive.
        var apps = CloudAppWatch.Limits()
        /// How long a call at the destination may be silent once the run is stopped. What it leaves behind is
        /// sorted out by the next run.
        public var stopping = Duration.seconds(20)

        public init() {}

        public init(retries: [Duration], reconnects: [Duration]) {
            self.retries = retries
            self.reconnects = reconnects
        }
    }

    /// Weak, because an open store keeps its volume from being ejected.
    private struct ActiveStore { weak var store: DestinationStore? }

    private let preset: Mutex<Preset>
    private let matcher: RuleMatcher
    private let profiles: [RuleProfile]
    private let catalogFolder: URL
    private let writer: Writer
    private let approvals: [RelativePath: Approval]
    private let acceptingUnclear: Bool
    private let patience: Patience
    private let batchSize: Int
    private let checksCompleted: Bool?
    private let stallLimit: Duration
    private let cloud: CloudSession
    private let save: @Sendable (Preset) throws -> Void
    private let connect: @Sendable (Preset) async -> FolderReference?
    private let hook: @Sendable (RunPoint) throws -> Void
    private let meter = ProgressMeter()
    private let gate = PauseGate()
    private let steps = StepCounter()
    let tuner: CopyTuner
    private let throttle: Throttle
    private let activeStore = Mutex(ActiveStore())
    private let activeLedger = Mutex<RunLedger?>(nil)
    private let lock = Mutex<RunLock?>(nil)
    /// The last look at the Photos library.
    private let photos = Mutex<PhotoSession?>(nil)
    /// Tests put sources here that are neither folders nor photos.
    let openSource: Mutex<RunPlaces.Opener>
    /// The threads that change what is already at the destination, of the current connection.
    private let moves = Mutex<IOThreadPool?>(nil)
    /// For everything besides copying, such as flushing while the workers continue.
    private let control = IOThreadPool(name: "Glider control", threads: 1, setup: OffloadedItems.neverDownload)

    /// Generous, because a single call may have to wait until a slow server has written its cache.
    package static let stallLimit = Duration.seconds(600)

    /// - `catalogFolder` has to be on a local disk. It holds one catalog per backup set.
    /// - `approvals` are what the user has confirmed for this run, by the folder name of the source.
    /// - `acceptingUnclear` gives up on files that an interrupted run has left in a state nobody can
    ///   explain. Without it, `RunFailure.unclearAfterInterruption` names them, and nothing is changed.
    /// - `save` has to store the preset for good. The first run calls it with the place and the
    ///   identifier of the new backup set before it copies anything.
    /// - `connect` tries to bring back a destination that was lost, each time before the run looks for it. It
    ///   returns another reference if the folder is in a new place.
    /// - `throttle` limits the speed. Its limit can change during the run. Without it, the limit of the preset stays.
    /// - `photos` is needed for a preset that backs up photos.
    public convenience init(
        preset: Preset, profiles: [RuleProfile], catalogFolder: URL, writer: Writer,
        approvals: [RelativePath: Approval] = [:], acceptingUnclear: Bool = false, patience: Patience = Patience(),
        cloud: any CloudAccess = ICloudAccess(), photos: (any PhotoLibrary)? = nil, throttle: Throttle? = nil,
        connect: @escaping @Sendable (Preset) async -> FolderReference? = { _ in nil }, save: @escaping @Sendable (Preset) throws -> Void
    ) {
        self.init(
            preset: preset, profiles: profiles, catalogFolder: catalogFolder, writer: writer, approvals: approvals,
            acceptingUnclear: acceptingUnclear, patience: patience, batchSize: 256, cloud: cloud, photos: photos, throttle: throttle, connect: connect, save: save, hook: { _ in })
    }

    /// `checksCompleted` says whether to distrust what the destination had confirmed before an
    /// interruption. Without it, that depends on whether the destination is a server.
    package init(
        preset: Preset, profiles: [RuleProfile], catalogFolder: URL, writer: Writer,
        approvals: [RelativePath: Approval] = [:], acceptingUnclear: Bool = false, patience: Patience, batchSize: Int,
        checksCompleted: Bool? = nil, stallLimit: Duration = stallLimit, cloud: any CloudAccess = ICloudAccess(),
        photos: (any PhotoLibrary)? = nil, throttle: Throttle? = nil,
        connect: @escaping @Sendable (Preset) async -> FolderReference? = { _ in nil }, save: @escaping @Sendable (Preset) throws -> Void,
        hook: @escaping @Sendable (RunPoint) throws -> Void
    ) {
        self.preset = Mutex(preset)
        tuner = CopyTuner(preset.concurrency)
        self.throttle = throttle ?? Throttle(preset.speedLimit)
        matcher = preset.matcher(profiles: profiles)
        self.profiles = profiles
        self.catalogFolder = catalogFolder
        self.writer = writer
        self.approvals = approvals
        self.acceptingUnclear = acceptingUnclear
        self.patience = patience
        self.batchSize = batchSize
        self.checksCompleted = checksCompleted
        self.stallLimit = stallLimit
        // Nobody can release what Photos has downloaded.
        self.cloud = CloudSession(
            access: cloud, mode: preset.photos != nil && preset.cloudMode == .saveSpace ? .keepLocal : preset.cloudMode, preset: preset,
            pauses: patience.iCloud, maximumFailures: 3 * max(4, Self.downloadThreads(preset)), apps: patience.apps)
        openSource = Mutex(RunPlaces.opener(photos, patience: patience.photos))
        self.connect = connect
        self.save = save
        self.hook = hook
    }

    private var currentPreset: Preset { preset.withLock { $0 } }

    // MARK: Preview

    /// Compares source and catalog like a run would, and checks the destination. Writes nothing. Call this once,
    /// because `progress` ends with it.
    public func preview() async throws -> ChangePlan {
        meter.start()
        defer { meter.stop() }
        let places = try await locate()
        try await onControl { [preset = currentPreset] in
            if let id = preset.backupSetID {
                _ = try DestinationStore.open(at: places.destination, expecting: id, avoiding: places.sourceURLs)
            } else if let found = try DestinationStore.find(at: places.destination, avoiding: places.sourceURLs) {
                throw DestinationError.alreadyABackupSet(found.id)
            }
        }
        var known = places.sources.map { KnownSource(name: $0.name) }
        let catalog = try existingCatalog()
        if let catalog {
            for (index, source) in places.sources.enumerated() {
                known[index] = try await KnownSource(
                    name: source.name, volumeID: source.identity?.volumeID, rootID: source.identity?.rootID, in: catalog)
                let approval = approvals[source.name] ?? Approval()
                known[index].mayBeEmpty = approval.allowsEmptySource
                if approval.allowsNewFolder, source.identity != nil { known[index].isSameFolder = true }
                known[index].damaged = damagedCopies(isPreview: true)
            }
        }
        return try await plan(places, known, catalog, isRun: false)
    }

    /// About the plan of the last preview. Empty without photos.
    public func photos(in plan: ChangePlan) -> PhotoCount? { photos.withLock(\.self)?.count(in: plan) }

    /// Whether a run of this plan would wait for the user before it replaces or removes copies.
    public func isHeld(_ plan: ChangePlan.Source) -> Bool { protection(for: plan).isHeld }

    private func protection(for plan: ChangePlan.Source) -> Protection {
        Protection(plan, strategy: currentPreset.strategy, approval: approvals[plan.name] ?? Approval())
    }

    // MARK: Pause

    public var isPaused: Bool { gate.isPaused }

    /// Stops reading and writing at the next opportunity, also in the middle of a file. Everything that is
    /// ready is published first, so little is lost if the Mac is switched off meanwhile.
    public func pause() async {
        gate.isPaused = true
        meter.change { $0.isPaused = true }
        // An error shows up again when the run continues.
        try? await activeLedger.withLock { $0 }?.commitAll()
    }

    public func resume() {
        meter.change { $0.isPaused = false }
        gate.isPaused = false
    }

    // MARK: Run

    /// Call this once.
    public func run() async -> RunReport {
        meter.start()
        var report = await withTaskCancellationHandler {
            await runThrough()
        } onCancel: {
            // A batch is published to its end, but only as long as the destination answers.
            control.hurry(patience.stopping)
            moves.withLock { $0 }?.hurry(patience.stopping)
            // What is left is little, and somebody waits for it.
            activeStore.withLock { $0.store }?.limitSpeed(with: nil)
        }
        meter.stop()
        report.times = meter.times
        return report
    }

    private func runThrough() async -> RunReport {
        var ledger: RunLedger?
        var store: DestinationStore?
        var catalog: Catalog?
        var failure: (any Error)?
        do {
            var places = try await locate()
            catalog = try existingCatalog()
            var recovered: Catalog.Run.ID?
            if let catalog {
                try lockSet(currentPreset.backupSetID!)
                try await requireSuitableStrategy(catalog)
                if let open = try await catalog.latestRun(), open.status == .running {
                    try await finishPatiently(open, &places, &store, catalog)
                    recovered = open.id
                }
                // Known before the destination is, so that a missing destination is recorded, too.
                ledger = try await makeLedger(catalog, recovered: recovered)
            }
            if store == nil { store = try await openStore(places) }
            if ledger == nil {
                let id = store!.backupSet.id
                try lockSet(id)
                catalog = try Catalog(at: catalogFile(id))
                ledger = try await makeLedger(catalog!, recovered: nil)
            }
            try await copyPatiently(&places, &store, ledger!, catalog!)
        } catch {
            failure = error
            if Task.isCancelled, Self.mayComeBack(error) {
                failure = CancellationError()
                // A canceled call did not return in time, or the connection broke at the same moment. Whatever
                // is ready but not published has to wait for the next run, or stopping could take minutes.
                await ledger?.disconnect(isServer: store.map(isServer) ?? false)
                store = nil
            }
        }
        meter.change { $0.phase = .finishing }

        guard let ledger else {
            unlockSet()
            var report = RunReport()
            report.status = failure is CancellationError ? .canceled : .failed
            report.failure = report.status == .failed ? failure : nil
            return report
        }
        // In a task of its own, because the end must not be cut short by a cancellation.
        var report = await Task { [failure] in await ledger.finish(after: failure) }.value
        report.losesPermissions = store?.losesPermissions ?? false
        cloud.describe(in: &report)
        await rememberDownloads()
        // Nothing depends on this. Without it, the next run would make the same copies once more.
        if let file = checkRecord { try? await CheckRecord.note(ledger.repairs, in: file) }
        report.photos = await notePhotoProgress(in: catalog, besides: report.omissions, isWritable: !ledger.isUnresolved)
        if let store, let catalog, [.complete, .omissions].contains(report.status), await !ledger.isUnresolved {
            report.albums = await updateAlbums(in: store, catalog, ledger.run)
        }
        if store != nil, await !ledger.isUnresolved, report.failure.map(RunLedger.isDestinationLost) != true {
            do { try await exportPatiently(ledger, &store) } catch { report.catalogExportFailure = error }
        }
        activeLedger.withLock { $0 = nil }
        unlockSet()
        return report
    }

    /// For the report, and for everyone who asks before the next run. Nothing else depends on it.
    private func notePhotoProgress(in catalog: Catalog?, besides omissions: [RunReport.Omission], isWritable: Bool) async -> PhotoProgress? {
        guard let photos = photos.withLock(\.self), let catalog else { return nil }
        // In a task of its own, because a canceled run has got somewhere, too.
        let findings = checkRecord.flatMap(CheckRecord.read)?.findings ?? []
        return await Task {
            let damaged = Set(findings.filter { $0.repair != .done }.map(\.entry))
            guard let progress = try? await photos.progress(catalog, besides: omissions, damaged) else { return nil }
            if isWritable { try? await catalog.save(progress) }
            return progress
        }.value
    }

    /// The backup itself is complete by now. Whatever is left here comes with the next one.
    private func updateAlbums(in store: DestinationStore, _ catalog: Catalog, _ run: Catalog.Run) async -> AlbumReport? {
        guard !Task.isCancelled, let session = photos.withLock(\.self), let albums = try? await session.albumFolders(catalog) else { return nil }
        let pool = IOThreadPool(name: "Glider albums", threads: 4, setup: OffloadedItems.neverDownload)
        // Its calls move files, too. So the next run has to wait for one that hangs.
        moves.withLock { $0 = pool }
        let folders = albumFolders(in: store, catalog, run, pool)
        try? await folders.update(albums)
        meter.change { $0.phase = .finishing }
        return folders.report
    }

    private func albumFolders(in store: DestinationStore, _ catalog: Catalog, _ run: Catalog.Run, _ pool: IOThreadPool) -> AlbumFolders {
        AlbumFolders(
            store: store, catalog: catalog, run: run.folderName, pool: pool, stallLimit: stallLimit, gate: gate, steps: steps, meter: meter, hook: hook)
    }

    /// The backup itself is complete by now. So a lost destination is waited for, but stopping ends that at
    /// once, and the next run catches up.
    private func exportPatiently(_ ledger: RunLedger, _ store: inout DestinationStore?) async throws {
        var delays = patience.reconnects[...], isBack = false
        while true {
            do {
                try await Task { [store, isBack] in try await export(ledger, to: store!, isBack: isBack) }.value
                return
            } catch where Self.mayComeBack(error) && !Task.isCancelled {
                store = nil
                do { store = try await reconnect(after: error, &delays).store } catch is CancellationError { throw error }
                isBack = true
                meter.change { $0.phase = .finishing }
            }
        }
    }

    private func export(_ ledger: RunLedger, to store: DestinationStore, isBack: Bool) async throws {
        if isBack {
            try await onControl { [writer] in _ = try store.claim(as: writer) }
            // A server that was gone may have lost moves of this run, and the journal still knows them.
            if isServer(store) { try await recovery(store, ledger.catalog).recover(ledger.run) }
        }
        let result: Result<Void, any Error>
        do { result = .success(try await catalogExport(ledger.catalog, to: store).publish()) } catch { result = .failure(error) }
        if case .failure(let error) = result, Self.mayComeBack(error) { throw error }
        // Nothing depends on this. The next run of this Mac takes over what is left.
        let settings = SavedSettings(currentPreset, profiles: profiles, backupSet: store.backupSet.id)
        try? await onControl { try store.save(settings) }
        try? await onControl {
            try store.clearStaging(of: ledger.run.folderName)
            try store.releaseClaim()
        }
        try result.get()
    }

    private func lockSet(_ id: UUID) throws {
        let new = try RunLock(catalogFile(id).appendingPathExtension("lock"))
        lock.withLock { $0 = new }
    }

    /// While a call hangs that may still move a file, it keeps the lock, and the next run has to wait.
    private func unlockSet() {
        let isQuiet = !hasHungCalls
        moves.withLock { $0 = nil }
        lock.withLock { lock in
            if isQuiet { lock?.release() }
            lock = nil
        }
    }

    private var hasHungCalls: Bool { control.status.hung > 0 || (moves.withLock { $0?.status.hung } ?? 0) > 0 }

    private func makeLedger(_ catalog: Catalog, recovered: Catalog.Run.ID?) async throws -> RunLedger {
        let preset = currentPreset
        let ledger = try await RunLedger(
            catalog: catalog, strategy: preset.strategy, meter: meter, batchSize: batchSize,
            accepted: preset.acceptedOmissions, recovered: recovered, hook: hook)
        activeLedger.withLock { $0 = ledger }
        return ledger
    }

    /// Earlier states of a versioned set need their versions. A mirror would overwrite them.
    private func requireSuitableStrategy(_ catalog: Catalog) async throws {
        guard currentPreset.strategy != .versioned else { return }
        guard try await !catalog.finishedRuns().contains(where: { $0.strategy == .versioned }) else {
            throw RunFailure.strategyNeedsNewBackupSet
        }
    }

    // MARK: Interruptions

    /// Closes a run that a crash or a lost connection has left open. Starts over if the connection breaks.
    private func finishPatiently(
        _ run: Catalog.Run, _ places: inout RunPlaces, _ store: inout DestinationStore?, _ catalog: Catalog
    ) async throws {
        store = try await openStore(places)
        var delays = patience.reconnects[...]
        while true {
            do {
                try await finish(run, in: store!, catalog)
                return
            } catch where Self.mayComeBack(error) {
                store = nil
                let found = try await reconnect(after: error, &delays)
                (places, store) = (found.places, found.store)
            }
        }
    }

    private func finish(_ run: Catalog.Run, in store: DestinationStore, _ catalog: Catalog) async throws {
        meter.change { $0.phase = .recovering }
        try await onControl { [writer] in _ = try store.claim(as: writer) }
        let recovery = recovery(store, catalog)
        // Closed already if only the cleaning up was interrupted.
        if try await catalog.run(run.id)?.status == .running {
            try await recovery.recover(run)
            try await catalog.finishRun(run.id, status: .failed)
        }
        try await recovery.cleanUp()
    }

    private func recovery(_ store: DestinationStore, _ catalog: Catalog) -> RunRecovery {
        RunRecovery(
            store: store, catalog: catalog, control: control, stallLimit: stallLimit, acceptingUnclear: acceptingUnclear,
            checksCompleted: isServer(store), lock: lock.withLock { $0 }, hook: hook)
    }

    private func catalogExport(_ catalog: Catalog, to store: DestinationStore) -> CatalogExport {
        CatalogExport(
            catalog: catalog, store: store, file: catalogFile(store.backupSet.id).appendingPathExtension("export"),
            control: control, stallLimit: stallLimit, hook: hook)
    }

    private func isServer(_ store: DestinationStore) -> Bool { checksCompleted ?? store.root.isNetwork }

    /// Copies, and starts over whenever the destination was gone and has come back. Source, destination and
    /// everything that was published before are checked again each time.
    private func copyPatiently(
        _ places: inout RunPlaces, _ store: inout DestinationStore?, _ ledger: RunLedger, _ catalog: Catalog
    ) async throws {
        var delays = patience.reconnects[...]
        var isFirst = true, lastBatch = 0
        while true {
            do {
                try await copy(places, to: store!, ledger, catalog, isFirst: isFirst)
                return
            } catch where Self.mayComeBack(error) {
                await ledger.disconnect(isServer: isServer(store!))
                if await ledger.recordedBatch > lastBatch { delays = patience.reconnects[...] }
                lastBatch = await ledger.recordedBatch
                isFirst = false
                store = nil
                let found = try await reconnect(after: error, &delays)
                (places, store) = (found.places, found.store)
            }
        }
    }

    /// Waits until the destination is there again and certainly the same: the volume with its share, and the
    /// identifier of the backup set. Whatever else appears at its path is left alone.
    ///
    /// The caller lets go of the old store first. Its open folder would keep macOS from unmounting a dead
    /// share, and from mounting it again.
    private func reconnect(
        after error: any Error, _ delays: inout ArraySlice<Duration>
    ) async throws -> (places: RunPlaces, store: DestinationStore) {
        meter.change { $0.phase = .waitingForDestination }
        var lastError = error
        while true {
            guard let delay = delays.popFirst() else { throw lastError }
            try await Task.sleep(for: delay)
            do {
                // A move that takes effect after the recovery would undo it or overwrite a version.
                if hasHungCalls { throw IOThreadPoolError.stalled }
                if let folder = await connect(currentPreset) { preset.withLock { $0.destination = folder } }
                let places = try await locate()
                return try await (places, openStore(places))
            } catch where Self.isAnotherSet(error) {
                lastError = error
            } catch DestinationError.wrongVolume, DestinationError.missingDestination {
                // The right volume was open a moment ago. What is left of it is an empty mount point or nothing, which
                // must not look like another drive to the user.
                lastError = DestinationError.connectionLost
            } catch where Self.mayComeBack(error) {
                // The first error says more than "not there yet".
                if case DestinationError.connectionLost = lastError {} else { lastError = error }
            }
        }
    }

    /// Two servers can have a share of the same name, and a volume can have lost the set. While waiting,
    /// that is no reason to give up, but the user has to know if it stays that way.
    private static func isAnotherSet(_ error: any Error) -> Bool {
        switch error {
        case DestinationError.otherBackupSet, DestinationError.noBackupSet: true
        default: false
        }
    }

    private static func mayComeBack(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError: false
        case is IOThreadPoolError, DestinationError.connectionLost, DestinationError.missingDestination,
             DestinationError.wrongVolume, DestinationError.failed(nil, _): true
        default: false
        }
    }

    // MARK: Copying

    private func copy(
        _ places: RunPlaces, to store: DestinationStore, _ ledger: RunLedger, _ catalog: Catalog, isFirst: Bool
    ) async throws {
        try await onControl { [writer] in _ = try store.claim(as: writer) }
        let recovery = recovery(store, catalog)
        if !isFirst {
            meter.change { $0.phase = .recovering }
            try await recovery.recover(ledger.run)
        }
        try await recovery.cleanUp()

        let preset = currentPreset
        func pool(_ name: String, _ threads: Int) -> IOThreadPool {
            IOThreadPool(name: name, threads: threads, setup: OffloadedItems.neverDownload)
        }
        let counts = tuner.counts
        let pools = CopyTuner.Pools(
            small: pool("Glider copy", counts.small), large: pool("Glider copy large", counts.large),
            moves: pool("Glider moves", counts.small))
        moves.withLock { $0 = pools.moves }
        if Task.isCancelled { pools.moves.hurry(patience.stopping) }
        let journal = try await onControl { try Journal(for: ledger.run, in: store) }
        try await ledger.connect(StepPublisher(
            store: store, journal: journal, runner: StepRunner(store: store, run: ledger.run, lock: lock.withLock { $0 }, hook: hook),
            moves: pools.moves, control: control, stallLimit: stallLimit, meter: meter, hook: hook))

        var known: [KnownSource] = []
        for source in places.sources {
            try await known.append(ledger.register(source, approval: approvals[source.name] ?? Approval()))
        }
        // Not those that this run has made again before the connection broke.
        let damaged = damagedCopies(), repaired = await ledger.repairs
        for index in known.indices { known[index].damaged = damaged.filter { repaired[$0.key] == nil } }
        let plan = try await plan(places, known, catalog, isRun: true)
        let sources = zip(zip(places.sources, known), plan.sources).map {
            CopyPhase.Source(access: $0.0.access, known: $0.1, protection: protection(for: $1))
        }
        var held: [RelativePath: ChangePlan.Extent] = [:]
        for (source, part) in zip(sources, plan.sources) where source.protection.isHeld { held[part.name] = part.extent }
        await ledger.note(plan, held: held)
        if let photos = places.photos { await ledger.omit(photos.omissions) }
        if !cloud.hasPlan { try await resumeDownloads(plan, sources) }
        cloud.note(plan)
        try await cloud.noteFailures(catalog.failedDownloads())

        // The budget is about files that Glider releases again. For photos, only the free space counts.
        let budget = places.photos == nil ? preset.downloadBudget ?? Preset.defaultDownloadBudget : .max
        let needed = Self.spaceNeeded(for: plan, preset.strategy, held: held, downloadBudget: budget)
        var free = try await onControl { try store.freeSpace() }
        if places.photos != nil, needed > free {
            // Copies in the folders for albums can be made again at any time. They must not keep new photos out.
            let copies = try await catalog.albumCopies().reduce(0) { $0 + ($1.sharesSpace ? 0 : $1.size) }
            if copies > 0, needed <= free + copies {
                try await albumFolders(in: store, catalog, ledger.run, pools.moves).update([])
                free = try await onControl { try store.freeSpace() }
            }
        }
        // Nobody knows how many photos are on this Mac, and the others need no space. If it gets too full, the run ends
        // without damage.
        let isKnown = places.photos == nil || preset.cloudMode != .localOnly
        guard needed <= free || !isKnown else { throw RunFailure.notEnoughSpace(needed: needed, free: free) }

        let lane = CloudLane(
            session: cloud, downloads: .init("Glider downloads", threads: Self.downloadThreads(preset)),
            releases: .init("Glider releases", threads: 4), proof: try await proof(store), budget: budget,
            reserve: preset.freeSpaceReserve ?? Preset.defaultFreeSpaceReserve, patience: patience.downloads,
            releaseTime: patience.releases, settling: patience.settling,
            spaceChecks: patience.spaceChecks, spacePatience: patience.space)
        let phase = CopyPhase(
            store: store, ledger: ledger, meter: meter, matcher: matcher, cloudMode: preset.cloudMode, strategy: preset.strategy,
            smallFiles: pools.small, largeFiles: pools.large, stallLimit: stallLimit, retryDelays: patience.retries,
            gate: gate, steps: steps, tuner: tuner, cloud: lane, hook: hook)
        tuner.report(to: meter)
        let tuning = Task { [tuner, gate, throttle, meter] in await tuner.run(pools, gate, throttle, meter) }
        defer { tuning.cancel() }
        let identifying = Task { [stallLimit] in try? await places.photos?.identify(catalog, stallLimit: stallLimit) }
        defer { identifying.cancel() }
        let watching = Task { await phase.watchApps() }
        defer {
            watching.cancel()
            cloud.needNothing()
            phase.lookAtApps()
        }
        do {
            try await phase.run(plan, of: sources)
            await Self.wait(for: identifying, atMost: patience.identifiers)
            if let photos = places.photos, let library = sources.first(where: { $0.name == PhotoArea.library.name }) {
                try await phase.backUpLists(photos.lists(catalog), of: library)
            }
        } catch where Self.mayComeBack(error) {
            tuner.connectionFailed()
            throw error
        }
    }

    // MARK: Damaged copies

    private var checkRecord: URL? { currentPreset.backupSetID.map { CheckRecord.file(for: $0, in: catalogFolder) } }

    /// What the last check has found, as far as a run may do something about it.
    private func damagedCopies(isPreview: Bool = false) -> [Catalog.Entry.ID: RestoreProblem] {
        checkRecord.flatMap(CheckRecord.read)?.toRepair(isPreview: isPreview) ?? [:]
    }

    // MARK: Downloads of earlier runs

    private var downloadRecord: URL? { currentPreset.backupSetID.map { catalogFile($0).appendingPathExtension("downloads") } }

    /// Lets this run release what an earlier one has downloaded. Files that are not part of the backup any more are
    /// forgotten, because they have no copy.
    private func resumeDownloads(_ plan: ChangePlan, _ sources: [CopyPhase.Source]) async throws {
        guard cloud.mode == .saveSpace, let file = downloadRecord, let record = DownloadRecord.read(file) else { return }
        let folders = sources.compactMap(\.access.folder)
        let untouched = (try? await onSources { record.untouched(in: folders) }) ?? []
        // The record has to survive a stop in this moment.
        try Task.checkCancellation()
        var found = Dictionary(untouched.map { ($0.item.fullPath, $0) }) { $1 }, downloads: [CloudSession.Download] = []
        for (source, part) in zip(sources, plan.sources) where !found.isEmpty {
            func take(_ path: RelativePath) {
                if let download = found.removeValue(forKey: part.name.appending(path)) { downloads.append(download) }
            }
            for entry in source.known.open { take(entry.path) }
            for item in part.items { take(item.path) }
        }
        cloud.resume(downloads)
    }

    /// Does not keep the end of a run waiting for a source that hangs.
    private func rememberDownloads() async {
        guard cloud.hasPlan, let file = downloadRecord else { return }
        let left = cloud.left, sources = currentPreset.sources
        // In a task of its own, because a stop is the main reason for downloads that are left.
        await Task {
            try? await onSources {
                let folders = try left.isEmpty ? [] : sources.compactMap { source in
                    try source.folder.map { try ScanSource(name: RelativePath(source.folderName), url: $0.locate()) }
                }
                try DownloadRecord(left, in: folders).write(to: file)
            }
        }.value
    }

    /// Not on the thread for the destination, which may hang when a run ends.
    private func onSources<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        let pool = IOThreadPool(name: "Glider downloads record", threads: 1, setup: OffloadedItems.neverDownload)
        return try await pool.run(stallLimit: .seconds(30)) { _ in try work() }
    }

    /// A versioned preset keeps the old copy. The others give its space back, and a volume that gets too
    /// full in between ends the run without damage.
    private static func spaceNeeded(
        for plan: ChangePlan, _ strategy: Strategy, held: [RelativePath: ChangePlan.Extent], downloadBudget: Int64
    ) -> Int64 {
        plan.sources.reduce(0) { total, source in
            source.items.reduce(total) { total, item in
                // What does not fit into the budget is not backed up.
                if case .repair(let isMissing) = item.change { return isMissing ? total + item.contentSize : total }
                guard item.change != .verifyAtSource, !item.needsDownload || item.contentSize <= downloadBudget else { return total }
                if item.isPlainlyNew { return total + item.contentSize }
                if item.movedFrom != nil, strategy != .versioned { return total }
                if held[source.name] != nil { return total }
                let old = strategy == .versioned ? 0 : item.previous?.version.size ?? 0
                return total + max(0, item.contentSize - old)
            }
        }
    }

    /// What it takes to trust a copy before the local one goes.
    private func proof(_ store: DestinationStore) async throws -> CopyRelease.Proof {
        if isServer(store) || Sandbox.isActive { return .readBack }
        return try await onControl { try store.canFlushMoves() ? .flushed : .none }
    }

    // MARK: Parts

    private func onControl<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await control.run(stallLimit: stallLimit) { _ in try work() }
    }

    private func locate() async throws -> RunPlaces {
        try await onControl { [preset = currentPreset, open = openSource.withLock(\.self)] in try RunPlaces(preset, open: open) }
    }

    private func catalogFile(_ id: UUID) -> URL { catalogFolder.appending(path: "\(id.uuidString).sqlite") }

    /// Returns nothing before the first run. An empty catalog in place of a lost one would take every
    /// file at the destination for a stranger.
    private func existingCatalog() throws -> Catalog? {
        guard let id = currentPreset.backupSetID else { return nil }
        guard FileManager.default.fileExists(atPath: catalogFile(id).path) else { throw RunFailure.missingCatalog }
        return try Catalog(at: catalogFile(id))
    }

    private func openStore(_ places: RunPlaces) async throws -> DestinationStore {
        let store = try await findOrCreateStore(places)
        activeStore.withLock { $0.store = store }
        store.limitSpeed(with: Task.isCancelled ? nil : throttle)
        return store
    }

    private func findOrCreateStore(_ places: RunPlaces) async throws -> DestinationStore {
        if let id = currentPreset.backupSetID {
            return try await onControl {
                try DestinationStore.open(at: places.destination, expecting: id, avoiding: places.sourceURLs)
            }
        }
        let store: DestinationStore
        if let unfinished = try await unfinishedSet(places) { store = unfinished } else { store = try await createStore(places) }
        var preset = currentPreset
        preset.destinationVolume = places.destination.volume
        preset.destinationSubfolder = places.destination.subfolder.description
        preset.backupSetID = store.backupSet.id
        try save(preset)
        self.preset.withLock { [preset] in $0 = preset }
        return store
    }

    /// The catalog comes first. If anything fails before the preset is saved, it shows that the empty
    /// backup set was made here.
    private func createStore(_ places: RunPlaces) async throws -> DestinationStore {
        try await onControl { [self] in
            let id = UUID()
            try FileManager.default.createDirectory(at: catalogFolder, withIntermediateDirectories: true)
            _ = try Catalog(at: catalogFile(id))
            do {
                return try DestinationStore.create(at: places.destination, avoiding: places.sourceURLs, id: id)
            } catch {
                // Nobody knows yet whether the set exists if the destination is gone.
                if error as? DestinationError != .connectionLost {
                    for suffix in ["", "-wal", "-shm"] {
                        try? FileManager.default.removeItem(atPath: catalogFile(id).path + suffix)
                    }
                }
                throw error
            }
        }
    }

    /// Cancels the task if it takes longer.
    private static func wait(for task: Task<Void?, Never>, atMost limit: Duration) async {
        let timer = Task {
            try await Task.sleep(for: limit)
            task.cancel()
        }
        await withTaskCancellationHandler { _ = await task.value } onCancel: { task.cancel() }
        timer.cancel()
    }

    private static func downloadThreads(_ preset: Preset) -> Int { min(preset.concurrency.downloads ?? ConcurrencyLimits.cloud.start, 32) }

    /// Finds a backup set that an earlier first run has created but could not enter into the preset.
    private func unfinishedSet(_ places: RunPlaces) async throws -> DestinationStore? {
        let found = try await onControl { try DestinationStore.find(at: places.destination, avoiding: places.sourceURLs) }
        guard let found else { return nil }
        guard FileManager.default.fileExists(atPath: catalogFile(found.id).path),
              try await Catalog(at: catalogFile(found.id)).latestRun() == nil
        else { throw DestinationError.alreadyABackupSet(found.id) }
        return try await onControl {
            let store = try DestinationStore.open(at: places.destination, expecting: found.id, avoiding: places.sourceURLs)
            guard try store.isUntouched() else { throw DestinationError.alreadyABackupSet(found.id) }
            return store
        }
    }

    private func plan(_ places: RunPlaces, _ known: [KnownSource], _ catalog: Catalog?, isRun: Bool) async throws -> ChangePlan {
        meter.change {
            $0.phase = .scanning
            $0.itemsFound = 0
            $0.scannedItem = nil
            $0.itemsKnown = known.reduce(0) { $0 + $1.open.count }
            $0.itemsSeenAgain = 0
            $0.filesDone = 0
            $0.bytesDone = 0
            $0.downloadsDone = 0
            $0.downloadedBytes = 0
        }
        var known = known
        if let photos = places.photos {
            try await photos.prepare(&known, catalog, .init(
                approval: approvals[PhotoArea.photos.name] ?? Approval(), isRun: isRun, stallLimit: stallLimit,
                progress: { [meter] count in meter.change { $0.itemsFound = count } }))
            self.photos.withLock { $0 = photos }
            try Task.checkCancellation()
            if isRun { try hook(.photosNamed) }
            meter.change { $0.itemsFound = 0 }
        }
        var planner = ChangePlanner(sources: known, matcher: matcher, cloudMode: currentPreset.cloudMode)
        for source in places.sources where source.identity == nil {
            planner.add(.unreadable(source.name, errno: source.errno))
        }
        let scanner = SourceScanner(
            places.sources.filter { $0.identity != nil }.map(\.access), matcher: matcher,
            thresholds: currentPreset.suggestions, prepareThread: OffloadedItems.allowListing)
        for await event in scanner.scan() {
            planner.add(event)
            if case .entry(let entry) = event {
                meter.change {
                    $0.itemsFound += 1
                    $0.scannedItem = entry.path
                    $0.itemsSeenAgain = planner.seenAgain
                }
            }
        }
        try Task.checkCancellation()
        meter.change { $0.scannedItem = nil }
        return planner.finish()
    }
}
