import Foundation
import Synchronization

/// Moments at which tests interfere, and at which later the process can be stopped on purpose.
enum RunPoint: Hashable, Sendable {
    /// Before each block of a source file.
    case reading(RelativePath)
    /// In `Current`, but not in the catalog yet.
    case published(RelativePath)
}

/// Carries out the plan of one run. Many tasks may wait here, but only the threads of the two pools
/// touch files, so their number is the number of copy workers.
struct CopyPhase: Sendable {
    static let largeFileSize: Int64 = 64 << 20

    struct Source: Sendable {
        let scan: ScanSource
        let known: KnownSource
    }

    private struct Work: Sendable {
        let source: Source
        let item: ChangePlan.Item
        var path: RelativePath { source.scan.name.appending(item.path) }
        var isLarge: Bool { item.contentSize >= CopyPhase.largeFileSize }
        var reportItem: RunReport.Item { .init(source: source.scan.name, path: item.path) }
    }

    private struct Package: Sendable {
        let source: Source
        let path: RelativePath
        let files: Int
        let bytes: Int64
        /// Reduced to what the catalog has of this package.
        let known: KnownSource
    }

    let store: DestinationStore
    let ledger: RunLedger
    let meter: ProgressMeter
    let matcher: RuleMatcher
    let cloudMode: CloudMode
    let smallFiles: IOThreadPool
    let largeFiles: IOThreadPool
    let stallLimit: Duration
    let retryDelays: [Duration]
    let hook: @Sendable (RunPoint) throws -> Void
    private let steps = StepCounter()
    private let failedFolders = FailedFolders()

    init(
        store: DestinationStore, ledger: RunLedger, meter: ProgressMeter, matcher: RuleMatcher, cloudMode: CloudMode,
        smallFiles: IOThreadPool, largeFiles: IOThreadPool, stallLimit: Duration, retryDelays: [Duration],
        hook: @escaping @Sendable (RunPoint) throws -> Void
    ) {
        self.store = store
        self.ledger = ledger
        self.meter = meter
        self.matcher = matcher
        self.cloudMode = cloudMode
        self.smallFiles = smallFiles
        self.largeFiles = largeFiles
        self.stallLimit = stallLimit
        self.retryDelays = retryDelays
        self.hook = hook
    }

    // MARK: Everything

    func run(_ plan: ChangePlan, of sources: [Source]) async throws {
        var folders: [Work] = [], small: [Work] = [], large: [Work] = [], packages: [Package] = []
        var filesTotal = 0, bytesTotal: Int64 = 0
        for (part, source) in zip(plan.sources, sources) {
            var finder = PackageFinder(source: source.scan, matcher: matcher)
            let list = Worklist(part) { finder.package(around: $0, isFolder: $1) }
            await ledger.omit(list.omissions)
            for item in list.folderUpdates { await ledger.add(item.folderUpdate, to: part.name) }
            folders += list.newFolders.map { Work(source: source, item: $0) }
            for item in list.files {
                let work = Work(source: source, item: item)
                if work.isLarge { large.append(work) } else { small.append(work) }
            }
            let found = Self.packages(list.packages, in: source, &finder)
            packages += found
            filesTotal += list.files.count + found.reduce(0) { $0 + $1.files }
            bytesTotal += list.files.reduce(0) { $0 + $1.contentSize } + found.reduce(0) { $0 + $1.bytes }
        }
        meter.change {
            $0.phase = .copying
            $0.filesTotal = filesTotal
            $0.bytesTotal = bytesTotal
        }

        _ = try await concurrently(folders) { try await createFolder($0) }
        let work = (small, large, packages)
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Apart, so that large files waiting for their worker do not keep small ones out.
            group.addTask { _ = try await concurrently(work.0) { try await backUp($0) } }
            group.addTask { _ = try await concurrently(work.1) { try await backUp($0) } }
            group.addTask { _ = try await concurrently(work.2) { try await backUp($0) } }
            while try await group.next() != nil {}
        }
    }

    private static func packages(
        _ amounts: [RelativePath: Worklist.Amount], in source: Source, _ finder: inout PackageFinder
    ) -> [Package] {
        guard !amounts.isEmpty else { return [] }
        func grouped(_ entries: [Catalog.Entry]) -> [RelativePath?: [Catalog.Entry]] {
            Dictionary(grouping: entries) { finder.package(around: $0.path, isFolder: $0.version.kind == .folder) }
        }
        let open = grouped(source.known.open), retained = grouped(source.known.retained)
        return amounts.sorted { $0.key < $1.key }.map { path, amount in
            var known = source.known
            known.open = open[path] ?? []
            known.retained = retained[path] ?? []
            return Package(source: source, path: path, files: amount.files, bytes: amount.bytes, known: known)
        }
    }

    /// Keeps enough tasks waiting to occupy all threads, but not one for each of a million files.
    private func concurrently<Item: Sendable, Result: Sendable>(
        _ items: [Item], _ body: @escaping @Sendable (Item) async throws -> Result
    ) async throws -> [Result] {
        try await withThrowingTaskGroup(of: Result.self) { group in
            var results: [Result] = []
            for (index, item) in items.enumerated() {
                if index >= 64, let result = try await group.next() { results.append(result) }
                try Task.checkCancellation()
                group.addTask { try await body(item) }
            }
            while let result = try await group.next() { results.append(result) }
            return results
        }
    }

    // MARK: Folders

    private func createFolder(_ work: Work) async throws {
        do {
            try await smallFiles.run(stallLimit: stallLimit) { _ in try store.createFolder(work.path) }
            let facts = work.item.facts
            await ledger.add(.added(.init(path: work.item.path, facts: facts)), to: work.source.scan.name, copied: facts)
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            failedFolders.add(work.path)
            await ledger.omit([.init(item: work.reportItem, reason: reason)])
        }
        try await ledger.commitIfDue()
    }

    // MARK: Single files

    private func backUp(_ work: Work) async throws {
        let portion = ProgressPortion(files: 1, bytes: work.item.contentSize, of: meter)
        defer { portion.finish() }
        do {
            if failedFolders.contain(work.path) {
                await ledger.omit([.init(item: work.reportItem, reason: .insideOmittedFolder)])
            } else if let old = work.item.previous?.version {
                if let facts = try await retrying({ try await verify(work, against: old, portion) }) {
                    await ledger.add(.sourceTouched(work.item.path, facts), to: work.source.scan.name)
                } else {
                    await ledger.omit([.init(item: work.reportItem, reason: .notYetSupported(.replacement))])
                }
            } else {
                let copy = try await retrying {
                    try await pool(for: work).run(stallLimit: stallLimit) { job in
                        let copy = try stage(work, portion, job)
                        do {
                            try publish(copy, at: work.path, job)
                        } catch {
                            try? store.discard(copy)
                            throw error
                        }
                        return copy
                    }
                }
                await ledger.add(copy, as: work.reportItem)
            }
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            await ledger.omit([.init(item: work.reportItem, reason: reason)])
        }
        try await ledger.commitIfDue()
    }

    private func pool(for work: Work) -> IOThreadPool { work.isLarge ? largeFiles : smallFiles }

    private func retrying<Value: Sendable>(_ attempt: () async throws -> Value) async throws -> Value {
        for delay in retryDelays {
            do { return try await attempt() } catch SourceError.changed {}
            try await Task.sleep(for: delay)
        }
        return try await attempt()
    }

    // MARK: Steps on a pool thread

    private func stage(_ work: Work, _ portion: ProgressPortion, _ job: IOJob) throws -> StagedCopy {
        try store.path(.current(work.path))   // before copying a file whose name cannot be kept
        let run = ledger.run.folderName, step = steps.next()
        let worker = "\(work.isLarge ? "large" : "small")-\(job.worker)"
        if work.item.facts.kind == .link {
            return try store.stageLink(work.path, in: work.source.scan, run: run, worker: worker, step: step)
        }
        return try counting(work, portion, job) { checkpoint, read in
            let file = try SourceFile(work.path, in: work.source.scan)
            return try store.stage(file, run: run, worker: worker, step: step, checkpoint: checkpoint, progress: read)
        }
    }

    /// Returns what the source says about the item now, or nothing if its contents have changed.
    private func verify(
        _ work: Work, against old: Catalog.Version, _ portion: ProgressPortion
    ) async throws -> FileFacts? {
        try await pool(for: work).run(stallLimit: stallLimit) { job in
            if old.kind == .link {
                let link = try SourceFile.link(work.path, in: work.source.scan)
                return link.target == old.linkTarget && link.facts.hasSizeAndTime(of: old) ? link.facts : nil
            }
            let file = try SourceFile(work.path, in: work.source.scan)
            guard file.facts.hasSizeAndTime(of: old) else { return nil }
            let sha256 = try counting(work, portion, job) { try file.checksum(checkpoint: $0, progress: $1) }
            return sha256 == old.sha256 ? file.facts : nil
        }
    }

    /// Takes the progress back if the attempt fails.
    private func counting<Value>(
        _ work: Work, _ portion: ProgressPortion, _ job: IOJob,
        _ body: (_ checkpoint: () throws -> Void, _ read: (Int) -> Void) throws -> Value
    ) throws -> Value {
        var count: Int64 = 0
        do {
            return try body({
                try hook(.reading(work.path))
                try job.checkpoint()
            }, {
                count += Int64($0)
                portion.read($0)
            })
        } catch {
            portion.takeBack(count)
            throw error
        }
    }

    private func publish(_ copy: StagedCopy, at path: RelativePath, _ job: IOJob) throws {
        try job.checkpoint()
        let place = DestinationPlace.current(path)
        do {
            try store.perform(Move(from: copy.place, to: place, copy: copy.destination))
        } catch let error as DestinationError {
            // A run that lost its destination may have moved files without recording them.
            guard case .nameTaken = error, try store.holds(copy, at: place, checkpoint: job.checkpoint) else { throw error }
            try store.discard(copy)
        }
        try hook(.published(path))
    }

    // MARK: Packages

    private enum PackageResult: Sendable {
        case staged(Work, StagedCopy)
        case touched(Work, FileFacts)
        case omitted(Work, RunReport.Reason)
        /// The contents differ from the backup.
        case replaced
        case changedMeanwhile
    }

    /// Publishes nothing until everything is staged and a second look finds the package unchanged.
    /// A retry covers the whole package, but copies only what has changed since the last attempt.
    private func backUp(_ package: Package) async throws {
        let portion = ProgressPortion(files: package.files, bytes: package.bytes, of: meter)
        defer { portion.finish() }
        let item = RunReport.Item(source: package.source.scan.name, path: package.path.belowSource)
        var staged: [RelativePath: StagedCopy] = [:]
        var reason = RunReport.Reason.changedWhileCopying

        for delay in [nil] + retryDelays {
            if let delay { try await Task.sleep(for: delay) }
            let before = await look(at: package)
            try Task.checkCancellation()
            let list = Worklist(before.plan)
            if list.needsMoreThanNewItems {
                reason = .notYetSupported(.replacement)
                break
            }
            for (path, copy) in staged where before.facts[path].map(copy.facts.isUnchanged) != true {
                staged[path] = nil
                portion.takeBack(copy.facts.kind == .file ? copy.facts.size : 0)
                try await discard([copy])
            }
            let kept = staged
            let results = try await concurrently(list.files.map { Work(source: package.source, item: $0) }) {
                try await prepare($0, kept: kept[$0.path], portion)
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
                case .omitted, .replaced: true
                case .changedMeanwhile: false
                }
            }
            guard isUnchanged else { continue }
            if results.contains(where: { if case .replaced = $0 { true } else { false } }) {
                reason = .notYetSupported(.replacement)
                break
            }
            try await publish(list, results, of: package)
            return
        }
        try await discard(Array(staged.values))
        await ledger.omit([.init(item: item, reason: reason)])
    }

    private func look(at package: Package) async -> (plan: ChangePlan.Source, facts: [RelativePath: FileFacts]) {
        let source = package.source.scan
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

    private func prepare(_ work: Work, kept: StagedCopy?, _ portion: ProgressPortion) async throws -> PackageResult {
        if let kept { return .staged(work, kept) }
        do {
            if let old = work.item.previous?.version {
                return try await verify(work, against: old, portion).map { .touched(work, $0) } ?? .replaced
            }
            return .staged(work, try await pool(for: work).run(stallLimit: stallLimit) { try stage(work, portion, $0) })
        } catch SourceError.changed, SourceError.missing {
            return .changedMeanwhile
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            return .omitted(work, reason)
        }
    }

    private func publish(_ list: Worklist, _ results: [PackageResult], of package: Package) async throws {
        let source = package.source.scan.name
        await ledger.omit(list.omissions)
        _ = try await concurrently(list.newFolders.map { Work(source: package.source, item: $0) }) { try await createFolder($0) }
        for folder in list.folderUpdates { await ledger.add(folder.folderUpdate, to: source) }
        _ = try await concurrently(results) { result in
            switch result {
            case .staged(let work, let copy):
                do {
                    try await smallFiles.run(stallLimit: stallLimit) { try publish(copy, at: work.path, $0) }
                    await ledger.add(copy, as: work.reportItem)
                } catch {
                    guard let reason = RunReport.Reason(error) else { throw error }
                    try await discard([copy])
                    await ledger.omit([.init(item: work.reportItem, reason: reason)])
                }
            case .touched(let work, let facts): await ledger.add(.sourceTouched(work.item.path, facts), to: source)
            case .omitted(let work, let reason): await ledger.omit([.init(item: work.reportItem, reason: reason)])
            case .replaced, .changedMeanwhile: break
            }
            try await ledger.commitIfDue()
        }
    }

    private func discard(_ copies: [StagedCopy]) async throws {
        _ = try await concurrently(copies) { copy in
            try await smallFiles.run(stallLimit: stallLimit) { _ in try store.discard(copy) }
        }
    }
}

/// Names for staged files. Never used twice, because an abandoned call may still write to its file.
private final class StepCounter: Sendable {
    private let count = Atomic(0)
    func next() -> String { String(count.add(1, ordering: .relaxed).newValue) }
}

private final class FailedFolders: Sendable {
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
    fileprivate var folderUpdate: Catalog.Change {
        if let previous, FileFacts.isSameSourceTime(previous.version.modifiedNanoseconds, facts.modifiedNanoseconds) {
            return .sourceTouched(path, facts)
        }
        return .replaced(.init(path: path, facts: facts), previous: .removed)
    }
}

extension Catalog.Change {
    fileprivate static func sourceTouched(_ path: RelativePath, _ facts: FileFacts) -> Self {
        .sourceTouched(path, inode: facts.inode, statusChangedNanoseconds: facts.statusChangedNanoseconds, mode: facts.mode)
    }
}

extension FileFacts {
    fileprivate func hasSizeAndTime(of version: Catalog.Version) -> Bool {
        size == version.size && Self.isSameSourceTime(modifiedNanoseconds, version.modifiedNanoseconds)
    }
}

extension RelativePath {
    /// Without the first component, which names the source.
    var belowSource: RelativePath? { try? RelativePath(validating: Array(bytes.drop { $0 != Self.slash }.dropFirst())) }
}
