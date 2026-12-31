import Foundation
import Synchronization

/// Carries out the plan of one run. Many tasks may wait here, but only the threads of the two pools
/// touch files, so their number is the number of copy workers.
///
/// Files are only prepared here, in the staging area. The ledger publishes them in batches.
struct CopyPhase: Sendable {
    static let largeFileSize: Int64 = 64 << 20

    struct Source: Sendable {
        let access: any SourceAccess
        let known: KnownSource
        let protection: Protection

        var name: RelativePath { access.name }
    }

    struct Work: Sendable {
        let source: Source
        let item: ChangePlan.Item
        var path: RelativePath { source.name.appending(item.path) }
        var isLarge: Bool { item.contentSize >= CopyPhase.largeFileSize }
        var reportItem: RunReport.Item { .init(source: source.name, path: item.path) }
    }

    struct Package: Sendable {
        let source: Source
        /// The same source. Packages exist only in folders.
        let folder: ScanSource
        let path: RelativePath
        let files: Int
        let bytes: Int64
        /// The part that has to come from iCloud, as far as the scan saw.
        var downloads: Int
        var downloadBytes: Int64
        /// How many copies the plan of the whole run wants to replace or remove here.
        let affected: Int
        /// Reduced to what the catalog has of this package.
        let known: KnownSource
        /// Nothing may be deleted in the whole source, so not here either.
        let mayDelete: Bool
    }

    let store: DestinationStore
    let ledger: RunLedger
    let meter: ProgressMeter
    let matcher: RuleMatcher
    let cloudMode: CloudMode
    let strategy: Strategy
    let smallFiles: IOThreadPool
    let largeFiles: IOThreadPool
    let stallLimit: Duration
    let retryDelays: [Duration]
    let gate: PauseGate
    let steps: StepCounter
    let tuner: CopyTuner
    let cloud: CloudLane
    let hook: @Sendable (RunPoint) throws -> Void
    let failedFolders = FailedFolders()
    /// For temporary copies of large photos.
    let copySpace: DownloadBudget

    init(
        store: DestinationStore, ledger: RunLedger, meter: ProgressMeter, matcher: RuleMatcher, cloudMode: CloudMode,
        strategy: Strategy, smallFiles: IOThreadPool, largeFiles: IOThreadPool, stallLimit: Duration,
        retryDelays: [Duration], gate: PauseGate, steps: StepCounter, tuner: CopyTuner, cloud: CloudLane,
        hook: @escaping @Sendable (RunPoint) throws -> Void
    ) {
        self.store = store
        self.ledger = ledger
        self.meter = meter
        self.matcher = matcher
        self.cloudMode = cloudMode
        self.strategy = strategy
        self.smallFiles = smallFiles
        self.largeFiles = largeFiles
        self.stallLimit = stallLimit
        self.retryDelays = retryDelays
        self.gate = gate
        self.steps = steps
        self.tuner = tuner
        self.cloud = cloud
        self.hook = hook
        copySpace = DownloadBudget(limit: .max, reserve: cloud.reserve)
    }

    // MARK: Everything

    /// First folders, because files need them. Deletions come last, so a run that is stopped early has
    /// added what is new and taken nothing away.
    func run(_ plan: ChangePlan, of sources: [Source]) async throws {
        var clearing: [Work] = [], folders: [Work] = [], small: [Work] = [], large: [Work] = [], packages: [Package] = []
        var online: [CloudJob] = []
        var deletions: [(source: Source, entries: [Catalog.Entry])] = []
        var filesTotal = 0, bytesTotal: Int64 = 0
        for (part, source) in zip(plan.sources, sources) {
            var finder = source.access.folder.map { PackageFinder(source: $0, matcher: matcher) }
            let list = Worklist(part, isHeld: source.protection.isHeld) { finder?.package(around: $0, isFolder: $1) }
            await ledger.omit(list.omissions)
            for item in list.folderUpdates { await ledger.add([[item.folderUpdate(in: part.name)]]) }
            clearing += list.clearingFolders.map { Work(source: source, item: $0) }
            folders += list.newFolders.map { Work(source: source, item: $0) }
            for item in list.files {
                let work = Work(source: source, item: item)
                if !item.isPresumedUnchanged, cloud.session.download(work.path) != nil {
                    // Fetched before the destination was lost, so it can still be released.
                    online.append(CloudJob(work: .file(work)))
                } else if source.access.folder == nil, item.facts.kind == .file, item.contentSize == 0 {
                    // Of unknown size, so it needs as much care as a download.
                    online.append(CloudJob(work: .file(work)))
                } else if work.isLarge {
                    large.append(work)
                } else {
                    small.append(work)
                }
            }
            online += list.downloads.map { CloudJob(work: .file(Work(source: source, item: $0))) }
            deletions.append((source, list.deletions))
            let found = self.packages(of: list, in: source, mayDelete: part.deletionBlock == nil, &finder)
            let unreleased = cloud.session.unreleased.keys
            for package in found {
                let isOnline = package.downloads > 0 || unreleased.contains { $0.isInside(package.path) }
                if isOnline { online.append(CloudJob(work: .package(package))) } else { packages.append(package) }
            }
            for entry in part.offloadedPackages {
                guard let folder = source.access.folder else { break }
                let package = try await offloadedPackage(entry, in: source, folder, mayDelete: part.deletionBlock == nil)
                online.append(CloudJob(work: .package(package)))
                filesTotal += package.files
                bytesTotal += package.bytes
            }
            let files = list.files + list.downloads
            filesTotal += files.count + found.reduce(0) { $0 + $1.files }
            bytesTotal += files.reduce(0) { $0 + $1.contentSize } + found.reduce(0) { $0 + $1.bytes }
        }
        online += releasesOnly(sources, besides: online)
        // These have to wait, because what Photos downloads stays here for a while.
        let photos = online.filter(\.isPhoto)
        online.removeAll(where: \.isPhoto)
        meter.change {
            $0.phase = clearing.isEmpty && folders.isEmpty ? .copying : .creatingFolders
            $0.foldersDone = 0
            $0.foldersTotal = clearing.count + folders.count
            $0.filesTotal = filesTotal
            $0.bytesTotal = bytesTotal
            $0.downloadsTotal = (online + photos).reduce(0) { $0 + $1.downloads }
            $0.downloadBytesTotal = (online + photos).reduce(0) { $0 + $1.downloadBytes }
        }

        try await clear(clearing)
        meter.change { $0.foldersDone += clearing.count }
        _ = try await concurrently(folders) { try await createFolder($0) }
        meter.change { $0.phase = .copying }
        let work = (small, large, packages, online)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    // Apart, so that large files waiting for their worker do not keep small ones out.
                    group.addTask { _ = try await concurrently(work.0) { try await backUp($0) } }
                    group.addTask { _ = try await concurrently(work.1) { try await backUp($0) } }
                    group.addTask { _ = try await concurrently(work.2) { try await backUp($0) } }
                    while try await group.next() != nil {}
                }
                cloud.isAlone.set()
            }
            group.addTask {
                try await backUpOnline(work.3)
                // What is left to copy is on this Mac.
                cloud.session.needNothing()
                lookAtApps()
            }
            while try await group.next() != nil {}
        }
        let late = cloud.late.take()
        try await backUpOnline(late.filter { !$0.isPhoto })
        try await backUpPhotos(photos + late.filter(\.isPhoto))
        try await retryFailedDownloads()
        try await retryRefusedReleases()
        for (source, entries) in deletions { try await remove(entries, of: source) }
        try await ledger.commitAll()
    }

    /// Finds what the catalog has of each package. Its earlier spelling belongs to it, too, and a file
    /// that had the name of the package. What leaves together with a folder above it is gone by then.
    private func packages(
        of list: Worklist, in source: Source, mayDelete: Bool, _ finder: inout PackageFinder?
    ) -> [Package] {
        let amounts = list.packages
        guard let folder = source.access.folder, !amounts.isEmpty else { return [] }
        let name = source.name
        let cleared = Set(list.clearingFolders.flatMap { $0.clearFirst.map(\.id) })
        let roots = Set(amounts.keys.map { SearchText.fold($0.bytes) })
        func grouped(_ entries: [Catalog.Entry]) -> [[UInt8]: [Catalog.Entry]] {
            var groups: [[UInt8]: [Catalog.Entry]] = [:]
            for entry in entries where !cleared.contains(entry.id) {
                let package = finder?.package(around: entry.path, isFolder: entry.version.kind == .folder)
                let root = SearchText.fold((package ?? name.appending(entry.path)).bytes)
                if roots.contains(root) { groups[root, default: []].append(entry) }
            }
            return groups
        }
        let open = grouped(source.known.open), retained = grouped(source.known.retained)
        return amounts.sorted { $0.key < $1.key }.map { path, amount in
            var known = source.known
            known.open = open[SearchText.fold(path.bytes)] ?? []
            known.retained = retained[SearchText.fold(path.bytes)] ?? []
            // It is there, or it would have been deleted as a whole. So nothing in it is no accident.
            known.mayBeEmpty = true
            return Package(
                source: source, folder: folder, path: path, files: amount.files, bytes: amount.bytes, downloads: amount.downloads,
                downloadBytes: amount.downloadBytes,
                affected: amount.affected + (strategy == .incremental ? 0 : amount.deletions), known: known, mayDelete: mayDelete)
        }
    }

    // MARK: Folders

    /// Makes room for folders. Whatever is inside them has to wait for this.
    private func clear(_ folders: [Work]) async throws {
        guard !folders.isEmpty else { return }
        for folder in folders { try await noteLosses(ofFolder: folder.item, in: folder.source) }
        let steps = folders.map { Step(folder: $0.item, of: $0.source.name, strategy) }
        await ledger.add(Self.levels(steps).map(\.steps))
        try await ledger.commitAll()
        for folder in folders where await ledger.hasOmitted(folder.reportItem) { failedFolders.add(folder.path) }
    }

    /// Groups steps by the depth of their path, the highest folders first.
    private static func levels(_ steps: [Step]) -> [(depth: Int, steps: [Step])] {
        Dictionary(grouping: steps) { $0.path.components.count }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private func createFolder(_ work: Work) async throws {
        try await gate.wait()
        do {
            if failedFolders.contain(work.path) {
                await ledger.omit([.init(item: work.reportItem, reason: .insideOmittedFolder)])
            } else {
                // Right away, because the files that go into it are published in any order.
                try await smallFiles.run(stallLimit: stallLimit) { _ in try store.createFolder(work.path) }
                try await noteLosses(ofFolder: work.item, in: work.source)
                tuner.small.finishedFile()
                await ledger.add([[Step(folder: work.item, of: work.source.name, strategy)]])
            }
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            failedFolders.add(work.path)
            await ledger.omit([.init(item: work.reportItem, reason: reason)])
        }
        meter.change { $0.foldersDone += 1 }
        try await ledger.commitIfDue()
    }

    /// The catalog has everything about a folder except for its attributes and its access control list.
    private func noteLosses(ofFolder item: ChangePlan.Item, in source: Source) async throws {
        let path = source.name.appending(item.path)
        let losses = try await smallFiles.run(stallLimit: stallLimit) { _ in source.access.losses(ofFolder: path) }
        await ledger.note(losses, of: .init(source: source.name, path: item.path))
    }

    // MARK: Single files

    /// Files that Glider makes itself, once everything else is recorded. They do not count as progress.
    func backUpLists(_ items: [ChangePlan.Item], of source: Source) async throws {
        for item in items { try await backUp(Work(source: source, item: item), isCounted: false) }
        try await ledger.commitAll()
    }

    private func backUp(_ work: Work, isCounted: Bool = true) async throws {
        try await gate.wait()
        let portion = isCounted ? ProgressPortion(files: 1, bytes: work.item.contentSize, of: meter) : ProgressPortion(files: 0, bytes: 0, of: meter)
        defer { portion.giveUp() }
        do {
            if let old = work.item.movedFrom, try await move(old, for: work) {
                portion.finish()
                return try await ledger.commitIfDue()
            }
            let space = try await spaceForCopy(of: work)
            defer { space?.giveBack() }
            if failedFolders.contain(work.path) {
                await ledger.omit([.init(item: work.reportItem, reason: .insideOmittedFolder)])
            } else if work.item.change == .verifyAtSource, let facts = try await retrying(work.path, { try await verify(work, portion) }) {
                await ledger.add([[touched(work, facts)]])
            } else if work.item.change == .verifyAtSource, !work.source.protection.allows(more: 1) {
                await ledger.omit([.init(item: work.reportItem, reason: .awaitingConfirmation)])
            } else if try await mayReplaceCopy(of: work) {
                let copy = try await retrying(work.path) { try await stage(work, portion) }
                if try await isAllowed(copy, work) { await add(copy, work) }
            }
        } catch SourceError.offloaded {
            if try await !isLeftForCloud(work) { portion.finish() }
            return try await ledger.commitIfDue()
        } catch CloudError.noSpace where isCounted {
            // If it is on this Mac, it waits for space like those that are not. Nobody has asked until now.
            do {
                if try await isHere(work) { cloud.late.add(.file(work), isMissing: false) } else if try await !isLeftForCloud(work) { portion.finish() }
            } catch {
                guard let reason = RunReport.Reason(error) else { throw error }
                await ledger.omit([.init(item: work.reportItem, reason: reason)])
                portion.finish()
            }
            return try await ledger.commitIfDue()
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            await ledger.omit([.init(item: work.reportItem, reason: reason)])
        }
        portion.finish()
        try await ledger.commitIfDue()
    }

    /// Returns false if the copy cannot simply go to its new path: if it has to stay for earlier states, or if it is not what
    /// the catalog knows.
    private func move(_ old: Catalog.Entry, for work: Work) async throws -> Bool {
        guard strategy != .versioned, let copy = old.version.destination, !failedFolders.contain(work.path) else { return false }
        let place = DestinationPlace.current(work.source.name.appending(old.path))
        guard try await smallFiles.run(stallLimit: stallLimit, { _ in try store.look(at: place) })?.matches(copy) == true else { return false }
        await ledger.add([[Step(moving: old, for: work.item, of: work.source.name, strategy)]])
        return true
    }

    private func add(_ copy: StagedCopy, _ work: Work) async {
        await ledger.add([[Step(copy, for: work.item, of: work.source.name, strategy)]])
        await ledger.note(copy.losses, of: work.reportItem)
    }

    /// False if someone has changed a damaged copy. It may have what nothing else has, so it stays, and the
    /// check goes on reporting it.
    func mayReplaceCopy(of work: Work) async throws -> Bool {
        guard work.item.isRepair, let previous = work.item.previous, let copy = previous.version.destination else { return true }
        let isKnown = try await smallFiles.run(stallLimit: stallLimit) { _ in
            do { return try store.look(at: .current(work.path)).map { $0.matches(copy) } ?? true } catch let error as DestinationError {
                guard RunReport.Reason(error) == .destinationChanged else { throw error }
                return false
            }
        }
        if !isKnown { await ledger.refuseRepair(of: previous.id) }
        return isKnown
    }

    /// The plan took a file with a damaged copy for unchanged. If it has other contents after all, it counts
    /// like every other change.
    func isAllowed(_ copy: StagedCopy, _ work: Work) async throws -> Bool {
        guard work.item.isRepair, let previous = work.item.previous, !copy.hasSameContents(as: previous.version),
              !work.source.protection.allows(more: 1) else { return true }
        try await discard([copy])
        await ledger.omit([.init(item: work.reportItem, reason: .awaitingConfirmation)])
        return false
    }

    private func touched(_ work: Work, _ facts: FileFacts) -> Step {
        Step(.sourceTouched(work.item.path, facts), at: work.item.path, of: work.source.name)
    }

    private func pool(for work: Work) -> IOThreadPool { work.isLarge ? largeFiles : smallFiles }

    /// Tries again after a while if the file changed meanwhile, or if the error may pass by itself.
    func retrying<Value: Sendable>(_ path: RelativePath, _ attempt: () async throws -> Value) async throws -> Value {
        for delay in retryDelays {
            do { return try await attempt() } catch where Self.mayPass(error) {
                if let reason = RunReport.Reason(error) { meter.log(.tryingAgain(reason), path) }
            }
            try await Task.sleep(for: delay)
            try await gate.wait()
        }
        return try await attempt()
    }

    private static let passingCodes: Set<Int32> = [EIO, EAGAIN, EBUSY, ETXTBSY, EINTR, EMFILE, ENFILE, ENOMEM, ENOBUFS]

    private static func mayPass(_ error: any Error) -> Bool {
        switch error {
        case SourceError.changed, CloudError.failed, CloudError.busy: true
        case SourceError.failed(_, let code), DestinationError.failed(.some, let code): passingCodes.contains(code)
        default: false
        }
    }

    // MARK: Steps on a pool thread

    /// A source that does not answer concerns only this file. Anything else that hangs is the destination.
    private func reading<Value: Sendable>(
        _ work: Work, isDownload: Bool = false, _ body: @escaping @Sendable (IOJob, SourceWatch) throws -> Value
    ) async throws -> Value {
        let watch = SourceWatch()
        do {
            if isDownload { return try await cloud.downloads.run(stallLimit: stallLimit) { try body($0, watch) } }
            return try await pool(for: work).run(stallLimit: stallLimit) { try body($0, watch) }
        } catch IOThreadPoolError.stalled where watch.isWaiting && !Task.isCancelled {
            if isDownload { throw CloudError.stalled }
            throw SourceError.failed(work.path, errno: ETIMEDOUT)
        }
    }

    private func isHere(_ work: Work) async throws -> Bool {
        guard let access = work.source.access as? PhotoAccess else { return true }
        return try await reading(work) { job, watch in try access.isHere(work.path, watch: watch, checkpoint: job.checkpoint) }
    }

    func stage(_ work: Work, _ portion: ProgressPortion, _ room: CopyRoom? = nil) async throws -> StagedCopy {
        let isDownload = room?.isDownload == true
        return try await reading(work, isDownload: isDownload) { job, watch in
            try store.path(.current(work.path))   // before copying a file whose name cannot be kept
            let run = ledger.run.folderName, step = steps.next()
            let worker = "\(isDownload ? "download" : work.isLarge ? "large" : "small")-\(job.worker)"
            let counter = work.isLarge ? tuner.large : tuner.small
            let size = work.item.contentSize
            var start = ContinuousClock.now
            if !isDownload { meter.log(.copying(size), work.path) }
            let copy: StagedCopy
            if work.item.facts.kind == .link, let folder = work.source.access.folder {
                copy = try store.stageLink(work.path, in: folder, run: run, worker: worker, step: step)
            } else {
                copy = try counting(work, portion, job, watch) { checkpoint, read in
                    if let old = work.item.movedFrom, let copy = try store.stageAgain(
                        work.source.name.appending(old.path), old.version, run: run, worker: worker, step: step, checkpoint: checkpoint, progress: { _ in }) {
                        read(Int(clamping: size))
                        return copy
                    }
                    let file: SourceFile
                    if let room, isDownload {
                        file = try download(work, room, watch, checkpoint)
                        start = .now
                        meter.log(.copying(file.facts.size), work.path)
                    } else {
                        file = try work.source.access.open(work.path, watch: watch, room, checkpoint: checkpoint)
                    }
                    return try store.stage(file, run: run, worker: worker, step: step, checkpoint: checkpoint) {
                        read($0)
                        counter.wrote($0)
                    }
                }
            }
            counter.finishedFile()
            meter.log(.copied(size, .now - start), work.path)
            try hook(.staged(work.path))
            return copy
        }
    }

    private struct Differs: Error {}

    /// Returns what the source says about the item now, or nothing if it differs from the backup.
    private func verify(_ work: Work, _ portion: ProgressPortion) async throws -> FileFacts? {
        let old = work.item.previous!.version
        // Reads only the source, which can be a hundred times as fast as copying.
        let counter = work.isLarge ? tuner.large : tuner.small
        meter.log(.comparing(work.item.contentSize), work.path)
        let facts: FileFacts? = try await reading(work) { job, watch in
            counter.didSomethingElse()
            if old.kind == .link, let folder = work.source.access.folder {
                let link = try SourceFile.link(work.path, in: folder)
                return link.target == old.linkTarget && link.facts.hasSizeAndTime(of: old) ? link.facts : nil
            }
            do {
                return try counting(work, portion, job, watch) { checkpoint, read in
                    let file = try work.source.access.open(work.path, watch: watch, nil, checkpoint: checkpoint)
                    guard file.facts.hasSizeAndTime(of: old), file.attributesChecksum() == old.attributesSHA256,
                          try file.checksum(checkpoint: checkpoint, progress: {
                              read($0)
                              counter.didSomethingElse()
                          }) == old.sha256
                    else { throw Differs() }
                    return file.facts
                }
            } catch is Differs { return nil }
        }
        if facts != nil { meter.log(.unchanged, work.path) }
        return facts
    }

    /// Takes the progress back if the attempt fails.
    private func counting<Value>(
        _ work: Work, _ portion: ProgressPortion, _ job: IOJob, _ watch: SourceWatch,
        _ body: (_ checkpoint: () throws -> Void, _ read: (Int) -> Void) throws -> Value
    ) throws -> Value {
        var count: Int64 = 0
        do {
            return try body({
                try watch.waiting { try hook(.reading(work.path)) }
                try gate.checkpoint(job)
            }, {
                count += Int64($0)
                portion.read($0)
            })
        } catch {
            portion.takeBack(count)
            throw error
        }
    }

    // MARK: Packages

    private enum PackageResult: Sendable {
        case staged(Work, StagedCopy)
        case touched(Work, FileFacts)
        case omitted(Work, RunReport.Reason)
        case awaitingConfirmation
        /// Someone has changed its damaged copy.
        case left
        case changedMeanwhile

        var missingDownload: RunReport.Reason? {
            if case .omitted(_, let reason) = self, reason.isMissingDownload { reason } else { nil }
        }
    }

    /// Publishes nothing until everything is staged and a second look finds the package unchanged.
    /// A retry covers the whole package, but copies only what has changed since the last attempt.
    ///
    /// With a `share` of the download budget, missing contents are fetched first. Without it, a package
    /// that lacks some waits until everything else is done.
    func backUp(_ package: Package, _ share: DownloadShare? = nil) async throws {
        let portion = ProgressPortion(files: package.files, bytes: package.bytes, of: meter)
        defer { portion.giveUp() }
        let item = RunReport.Item(source: package.source.name, path: package.path.belowSource)
        var staged: [RelativePath: StagedCopy] = [:]
        var reason = RunReport.Reason.changedWhileCopying
        var allowed = package.affected

        for delay in [nil] + retryDelays {
            if let delay {
                meter.log(.tryingAgain(reason), package.path)
                try await Task.sleep(for: delay)
            }
            try await gate.wait()
            if failedFolders.contain(package.path) {
                reason = .insideOmittedFolder
                break
            }
            // macOS only fetches it as a whole. Just looking into it would do that, too.
            if try await isOffloaded(package) {
                if cloudMode == .localOnly {
                    reason = .onlineOnly
                    break
                }
                if package.source.protection.isHeld, !package.known.open.isEmpty {
                    reason = .awaitingConfirmation
                    break
                }
                guard let share else {
                    try await discard(Array(staged.values))
                    return cloud.late.add(.package(package))
                }
                do { try await fetch(item, .folder, size: package.bytes, in: package.source, share) } catch {
                    guard let failed = RunReport.Reason(error) else { throw error }
                    reason = failed
                    if Self.mayPass(error) { continue }
                    break
                }
            }
            let before = await look(at: package)
            try Task.checkCancellation()
            let list = Worklist(before.plan)
            if list.isBlocked || !list.deletions.isEmpty && !package.mayDelete {
                reason = .inTheWay
                break
            }
            // A package inside this one could be offloaded on its own, but nothing says that macOS does that.
            if list.lacksContents || !before.plan.offloadedPackages.isEmpty {
                reason = .onlineOnly
                break
            }
            if !list.downloads.isEmpty {
                guard let share else {
                    try await discard(Array(staged.values))
                    return cloud.late.add(.package(package))
                }
                // All of it has to be here at the same time, or it could not be compared in the end.
                let needed = list.downloads.reduce(0) { $0 + $1.contentSize }
                guard share.grow(to: needed) else {
                    reason = .exceedsDownloadBudget(needed: needed)
                    break
                }
            }
            if list.changesExistingCopies, package.source.protection.isHeld {
                reason = .awaitingConfirmation
                break
            }
            // It may have changed a lot since the scan.
            let affected = Protection.affected(before.plan.extent, strategy)
            if affected > allowed {
                guard package.source.protection.allows(more: affected - allowed) else {
                    reason = .awaitingConfirmation
                    break
                }
                allowed = affected
            }
            for (path, copy) in staged where before.facts[path].map(copy.facts.isUnchanged) != true {
                staged[path] = nil
                portion.takeBack(copy.facts.kind == .file ? copy.facts.size : 0)
                try await discard([copy])
            }
            let kept = staged
            let results = try await concurrently((list.files + list.downloads).map { Work(source: package.source, item: $0) }) {
                try await prepare($0, kept: kept[$0.path], portion, share)
            }
            for case .staged(let work, let copy) in results { staged[work.path] = copy }

            let after = await look(at: package)
            try Task.checkCancellation()
            func isAsBefore(_ facts: FileFacts, _ path: RelativePath) -> Bool {
                before.facts[path].map(facts.isUnchanged) == true
            }
            let isUnchanged = before.facts.count == after.facts.count && after.facts.allSatisfy { isAsBefore($1, $0) } && results.allSatisfy {
                switch $0 {
                case .staged(let work, let copy): isAsBefore(copy.facts, work.path)
                case .touched(let work, let facts): isAsBefore(facts, work.path)
                case .omitted, .awaitingConfirmation, .left: true
                case .changedMeanwhile: false
                }
            }
            guard isUnchanged else {
                reason = .changedWhileCopying
                continue
            }
            // The rest alone would be a package that never existed.
            if let missing = results.lazy.compactMap(\.missingDownload).first {
                reason = missing
                // Offloaded only now, or a failure that may pass. The next look plans the download again.
                switch missing {
                case .onlineOnly, .downloadFailed: continue
                default: break
                }
                break
            }
            if results.contains(where: { if case .awaitingConfirmation = $0 { true } else { false } }) {
                reason = .awaitingConfirmation
                break
            }
            return try await publish(list, results, of: package, after.facts, portion, share)
        }
        try await discard(Array(staged.values))
        await ledger.omit([.init(item: item, reason: reason)])
        portion.finish()
    }

    func look(at package: Package) async -> (plan: ChangePlan.Source, facts: [RelativePath: FileFacts]) {
        let source = package.folder
        let folder = package.path.belowSource.map { source.url.appending(path: $0.description) } ?? source.url
        var planner = ChangePlanner(sources: [package.known], matcher: matcher, cloudMode: cloudMode)
        // The planner expects the source first, and only its presence counts.
        planner.add(.entry(ScannedEntry(path: source.name, facts: .init(
            kind: .folder, size: 0, modifiedNanoseconds: 0, statusChangedNanoseconds: 0, inode: 0, mode: 0, isOffloaded: false))))
        var facts: [RelativePath: FileFacts] = [:]
        let scanner = SourceScanner(
            sources: [ScanSource(name: package.path, url: folder)], matcher: matcher, prepareThread: OffloadedItems.allowListing)
        for await event in scanner.scan() {
            planner.add(event)
            if case .entry(let entry) = event { facts[entry.path] = entry.facts }
        }
        return (planner.finish().sources[0], facts)
    }

    private func prepare(
        _ work: Work, kept: StagedCopy?, _ portion: ProgressPortion, _ share: DownloadShare?
    ) async throws -> PackageResult {
        if let kept { return .staged(work, kept) }
        do {
            if let share, work.item.needsDownload { try await fetch(work, share) }
            if work.item.change == .verifyAtSource {
                if let facts = try await verify(work, portion) { return .touched(work, facts) }
                guard work.source.protection.allows(more: 1) else { return .awaitingConfirmation }
            }
            guard try await mayReplaceCopy(of: work) else { return .left }
            let copy = try await stage(work, portion)
            return try await isAllowed(copy, work) ? .staged(work, copy) : .awaitingConfirmation
        } catch SourceError.changed, SourceError.missing {
            return .changedMeanwhile
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            return .omitted(work, reason)
        }
    }

    /// Puts everything into one batch, so that a crash cannot leave half of it.
    private func publish(
        _ list: Worklist, _ results: [PackageResult], of package: Package, _ facts: [RelativePath: FileFacts],
        _ portion: ProgressPortion, _ share: DownloadShare?
    ) async throws {
        let source = package.source.name
        var isComplete = list.omissions.isEmpty
        await ledger.omit(list.omissions)
        var files: [Step] = [], copies: [Work] = []
        for result in results {
            switch result {
            case .staged(let work, let copy):
                files.append(Step(copy, for: work.item, of: source, strategy))
                copies.append(work)
                await ledger.note(copy.losses, of: work.reportItem)
            case .touched(let work, let facts): files.append(touched(work, facts))
            case .omitted(let work, let reason):
                isComplete = false
                await ledger.omit([.init(item: work.reportItem, reason: reason)])
            case .left: isComplete = false
            case .awaitingConfirmation, .changedMeanwhile: break
            }
        }
        files += list.folderUpdates.map { $0.folderUpdate(in: source) }
        for item in list.clearingFolders + list.newFolders { try await noteLosses(ofFolder: item, in: package.source) }
        let folders = (list.clearingFolders + list.newFolders).map { Step(folder: $0, of: source, strategy) }
        let sequence = Self.levels(folders).map(\.steps) + [files] + removals(of: list.deletions, source)
        portion.finish()
        if let share {
            let whole = WholePackage(package: package, facts: facts, isComplete: isComplete)
            return try await publishAndRelease(sequence, copies, whole, share)
        }
        await ledger.add(sequence)
        try await ledger.commitIfDue()
    }

    private func discard(_ copies: [StagedCopy]) async throws {
        _ = try await concurrently(copies) { copy in
            try await smallFiles.run(stallLimit: stallLimit) { _ in try store.discard(copy) }
        }
    }

    // MARK: Deletions

    /// Looks at the source once more, because hours may have passed since the scan. What is there again
    /// is left for the next run.
    private func remove(_ entries: [Catalog.Entry], of source: Source) async throws {
        try await gate.wait()
        let name = source.name
        let gone = try await concurrently(entries.chunked(by: 256)) { entries in
            try await smallFiles.run(stallLimit: stallLimit) { job in
                try entries.filter {
                    try job.checkpoint()
                    return source.access.isMissing(name.appending($0.path))
                }
            }
        }.flatMap(\.self)
        for chunk in gone.filter({ $0.version.kind != .folder }).chunked(by: 256) {
            try await gate.wait()
            await ledger.add([chunk.map { Step(deletionOf: $0, of: name, strategy) }])
            try await ledger.commitIfDue()
        }
        try await ledger.commitAll()
        await ledger.add(removals(of: gone.filter { $0.version.kind == .folder }, name))
    }

    /// Files first, then folders from the bottom up.
    private func removals(of entries: [Catalog.Entry], _ source: RelativePath) -> StepSequence {
        let steps = entries.map { Step(deletionOf: $0, of: source, strategy) }
        let files = steps.filter { $0.clears[0].kind != .folder }
        return [files] + Self.levels(steps.filter { $0.clears[0].kind == .folder }).reversed().map(\.steps)
    }
}

extension Array {
    fileprivate func chunked(by size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

/// Names for staged files. Never used twice, because an abandoned call may still write to its file.
final class StepCounter: Sendable {
    private let count = Atomic(0)
    func next() -> String { String(count.add(1, ordering: .relaxed).newValue) }
}

final class FailedFolders: Sendable {
    private let folders = Mutex<Set<RelativePath>>([])
    func add(_ path: RelativePath) { _ = folders.withLock { $0.insert(path) } }
    func contain(_ path: RelativePath) -> Bool {
        folders.withLock { folders in !folders.isEmpty && path.andParents.contains(where: folders.contains) }
    }
}

/// macOS downloads an offloaded item as soon as someone reads it. These settings apply to one thread.
enum OffloadedItems {
    /// For threads that read files. Reading an offloaded one fails instead.
    static let neverDownload: @Sendable () -> Void = { set(IOPOL_MATERIALIZE_DATALESS_FILES_OFF) }
    /// For scan threads, which open no files. The listing of a folder can be offloaded, too.
    static let allowListing: @Sendable () -> Void = { set(IOPOL_MATERIALIZE_DATALESS_FILES_ON) }

    private static func set(_ value: Int32) {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, value)
    }
}

extension ChangePlan.Item {
    /// Folders have no contents, so a new time needs a new entry but no place for the old one. New
    /// permissions alone do not make a new version.
    fileprivate func folderUpdate(in source: RelativePath) -> Step {
        if let previous, FileFacts.isSameSourceTime(previous.version.modifiedNanoseconds, facts.modifiedNanoseconds) {
            return Step(.sourceTouched(path, facts), at: path, of: source)
        }
        return Step(.replaced(.init(path: path, facts: facts), previous: .removed), at: path, of: source)
    }
}

extension FileFacts {
    func hasSizeAndTime(of version: Catalog.Version) -> Bool {
        size == version.size && Self.isSameSourceTime(modifiedNanoseconds, version.modifiedNanoseconds)
    }
}

extension RelativePath {
    /// Without the first component, which names the source.
    var belowSource: RelativePath? { try? RelativePath(validating: Array(bytes.drop { $0 != Self.slash }.dropFirst())) }
}
