import Foundation
import GliderEngine
import Synchronization

/// Measures complete backup runs of the real engine.
public enum SpeedBench {
    /// Runs until done or until the task is canceled, and removes everything it has created either way.
    public static func run(_ arguments: [String], log: @escaping @Sendable (String) -> Void) async throws {
        guard let path = arguments.first, !path.hasPrefix("--") else {
            log(BenchOptions.usage)
            throw OptionError.missingValue("folder")
        }
        let options: BenchOptions
        do { options = try BenchOptions(Array(arguments.dropFirst())) } catch {
            log(BenchOptions.usage)
            throw error
        }
        let folder = try await blocking { _ in try BenchFolder.check(URL(filePath: path, directoryHint: .isDirectory)) }
        if options.onlyCleans {
            let folders = try await blocking { _ in try BenchFolder.leftovers(in: folder) }
            for folder in folders { await remove(folder, log) }
            log("\(folders.count) folders of earlier runs")
            return
        }
        BenchEstimate(options).lines(options).forEach(log)
        if options.onlyEstimates { return }

        let local = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "glider-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: local) }
        try await blocking { stop in try prepare(options, in: local, stop, log) }
        let target = try await blocking { _ in try BenchFolder(in: folder) }
        log("run folder: \((target.path as NSString).lastPathComponent)")

        let bench = Bench(options: options, local: local, target: target, log: log)
        let failure: (any Error)?
        do {
            try await bench.measure()
            failure = nil
        } catch { failure = error }
        if let table = bench.table(isComplete: failure == nil) {
            log(table)
            if let output = options.output { try? Data(table.utf8).write(to: output) }
        }
        if let failure { log("stopped: \(failure)") }
        // On its own, because a cancellation must not keep it from cleaning up.
        await Task { await remove(target, log) }.value
        if let failure { throw failure }
    }

    private static func remove(_ folder: BenchFolder, _ log: @escaping @Sendable (String) -> Void) async {
        log("cleaning up \((folder.path as NSString).lastPathComponent)")
        let start = now()
        let result = try? await blocking { _ in folder.remove() }
        log("cleanup: \(result?.deleted ?? 0) files deleted in \(duration(Double(now() - start) / 1e9)), \(result?.problems.count ?? 0) problems")
        for problem in result?.problems.prefix(10) ?? [] { log("cleanup problem: \(problem)") }
        if result?.problems.isEmpty == false { log("Run it again with --clean once the destination is reachable.") }
    }

    private static func prepare(_ options: BenchOptions, in local: URL, _ stop: StopSignal, _ log: (String) -> Void) throws {
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let samples = Set([options.serialFiles, options.parallelFiles])
        let needed = samples.reduce(Int64(options.largeFiles) * Int64(options.largeMegabytes) * 1_000_000) {
            $0 + TestSet(count: $1).amount(excluding: false).bytes
        }
        let free = try local.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        // Creating files rounds up to whole blocks and needs metadata.
        if let free, free < needed * 2 + Int64(options.files) * 1_000 { throw BenchError.notEnoughLocalSpace(needed: needed * 2) }
        log("creating the test set, \(needed.formatted(.byteCount(style: .file)))")
        let payload = Payload()
        for count in samples.union([options.files]) {
            try TestSet(count: count).create(
                at: smallFiles(count, in: local).path(percentEncoded: false), withContents: samples.contains(count), payload: payload, stop: stop)
        }
        if options.largeFiles > 0 {
            try TestSet.createLargeFiles(
                options.largeFiles, megabytes: options.largeMegabytes, at: largeFiles(in: local).path(percentEncoded: false), payload: payload,
                stop: stop)
        }
    }

    static func smallFiles(_ count: Int, in local: URL) -> URL { local.appending(path: "small \(count)") }
    static func largeFiles(in local: URL) -> URL { local.appending(path: "large") }

    /// Runs blocking calls on a thread of their own.
    static func blocking<Value: Sendable>(_ body: @escaping @Sendable (StopSignal) throws -> Value) async throws -> Value {
        let stop = StopSignal()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread { continuation.resume(with: Result { try body(stop) }) }.start()
            }
        } onCancel: { stop.stop() }
    }
}

private final class Bench: Sendable {
    private let options: BenchOptions
    private let local: URL
    private let target: BenchFolder
    private let log: @Sendable (String) -> Void
    private let results = Shared<[BenchResult]>([])
    private let scans = Shared<[Bool: [Double]]>([:])

    init(options: BenchOptions, local: URL, target: BenchFolder, log: @escaping @Sendable (String) -> Void) {
        self.options = options
        self.local = local
        self.target = target
        self.log = log
    }

    func table(isComplete: Bool) -> String? {
        guard !results.value.isEmpty else { return nil }
        var info = statfs()
        let isKnown = statfs(target.path, &info) == 0
        let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return BenchTable(
            options: options, volume: isKnown ? type : "unknown", results: results.value, scans: scans.value, isComplete: isComplete).text
    }

    func measure() async throws {
        var settings: [BenchSetting] = []
        for excluding in [false, true] {
            for isParallel in [false, true] { settings.append(.init(load: .small, isParallel: isParallel, excluding: excluding)) }
        }
        if options.largeFiles > 0 {
            for isParallel in [false, true] { settings.append(.init(load: .large, isParallel: isParallel, excluding: false)) }
        }
        var random = SeededGenerator(state: options.seed)
        for round in 1...options.rounds {
            for excluding in [false, true] { try await scanWholeSet(excluding) }
            for setting in settings.shuffled(using: &random) { try await measure(setting, round) }
        }
    }

    // MARK: One setting

    private func preset(_ name: String, _ source: URL, _ setting: BenchSetting) -> Preset {
        func reference(_ url: URL) -> FolderReference {
            FolderReference(bookmark: Data(), lastKnownPath: url.path(percentEncoded: false).removingLastSlash)
        }
        var preset = Preset(
            name: name, sources: [.init(folderName: "Source", folder: reference(source))], destination: reference(target.data),
            strategy: .versioned)
        preset.destinationSubfolder = name
        preset.cloudMode = .localOnly
        if setting.excluding { preset.rules = [Rule(kind: .folderName(TestSet.excludedFolder))] }
        preset.concurrency = switch (setting.load, setting.isParallel) {
        case (.small, false): .init(smallCopies: 1, largeCopies: 1)
        case (.small, true): .init(smallCopies: options.workers)
        case (.large, let isParallel): .init(smallCopies: 1, largeCopies: isParallel ? 2 : 1)
        }
        return preset
    }

    private func coordinator(_ preset: Preset, _ saved: Shared<Preset>) -> RunCoordinator {
        RunCoordinator(
            preset: preset, profiles: [], catalogFolder: local.appending(path: "catalogs"), writer: Writer(macID: "bench", macName: "bench"),
            save: { new in saved.update { $0 = new } })
    }

    private func scanWholeSet(_ excluding: Bool) async throws {
        try Task.checkCancellation()
        let setting = BenchSetting(load: .small, isParallel: true, excluding: excluding)
        let preset = preset("scan", SpeedBench.smallFiles(options.files, in: local), setting)
        let start = now()
        let plan = try await coordinator(preset, Shared(preset)).preview()
        let seconds = Double(now() - start) / 1e9
        let expected = TestSet(count: options.files).amount(excluding: excluding).files
        guard plan.isComplete, plan.summary.new.files == expected else { throw BenchError.runFailed("the scan found \(plan.summary.new.files) files") }
        scans.update { $0[excluding, default: []].append(seconds) }
        log("scan of the whole set, exclusions \(excluding ? "on" : "off"): \(expected) files in \(duration(seconds))")
    }

    private func measure(_ setting: BenchSetting, _ round: Int) async throws {
        try Task.checkCancellation()
        let count = setting.isParallel ? options.parallelFiles : options.serialFiles
        let source = setting.load == .small ? SpeedBench.smallFiles(count, in: local) : SpeedBench.largeFiles(in: local)
        let name = "\(round)-\(setting.load)-\(setting.isParallel ? "parallel" : "serial")\(setting.excluding ? "-exclusions" : "")"
        let saved = Shared(preset(name, source, setting))
        var result = BenchResult(setting: setting, round: round)
        guard let first = try await backUp(saved), let second = try await backUp(saved) else {
            log("\(name): the connection was lost, so this does not count")
            return
        }
        (result.first, result.second, result.workers) = (first.run, second.run, first.workers)
        let start = now()
        let threads = setting.load == .large ? (setting.isParallel ? 2 : 1) : (setting.isParallel ? options.workers ?? 8 : 1)
        (result.verifiedFiles, result.damagedFiles) = try await verify(saved.value, threads)
        result.verification = Double(now() - start) / 1e9
        guard result.verifiedFiles == first.run.files else { throw BenchError.runFailed("\(result.verifiedFiles) copies in the catalog") }
        results.update { $0.append(result) }
        log(
            "\(name): \(first.run.files) files in \(duration(first.run.transfer)), \(format(first.run.filesPerSecond)) files/s, "
                + "\(format(first.run.megabytesPerSecond)) MB/s, second run copied \(second.run.files), verified in \(duration(result.verification)), "
                + "\(result.damagedFiles) damaged")
    }

    /// Returns nothing if the run had to wait for the destination, because its times would say nothing.
    private func backUp(_ preset: Shared<Preset>) async throws -> (run: BenchResult.Run, workers: ClosedRange<Int>)? {
        let coordinator = coordinator(preset.value, preset)
        let isLarge = preset.value.concurrency.smallCopies == 1 && preset.value.concurrency.largeCopies == 2
        let reading = Task {
            var workers: ClosedRange<Int>?
            for await progress in coordinator.progress {
                guard let count = isLarge ? progress.largeCopies : progress.smallCopies else { continue }
                workers = min(workers?.lowerBound ?? count, count)...max(workers?.upperBound ?? count, count)
            }
            return workers ?? 0...0
        }
        let report = await coordinator.run()
        let workers = await reading.value
        if report.status == .canceled { throw CancellationError() }
        guard report.status == .complete else {
            throw BenchError.runFailed("\(report.failure.map { "\($0)" } ?? "\(report.omissions.count) files were left out")")
        }
        guard report.times[.waitingForDestination] == nil else { return nil }
        func seconds(_ phases: RunProgress.Phase...) -> Double { phases.reduce(0) { $0 + (report.times[$1] ?? .zero) / .seconds(1) } }
        return (
            BenchResult.Run(
                files: report.copied.files, folders: report.copied.folders, bytes: report.copied.bytes, scan: seconds(.scanning),
                transfer: seconds(.creatingFolders, .copying), rest: seconds(.preparing, .recovering, .finishing)),
            workers)
    }

    /// Reads every copy back, like an integrity check does.
    private func verify(_ preset: Preset, _ threads: Int) async throws -> (files: Int, damaged: Int) {
        guard let id = preset.backupSetID, let volume = preset.destinationVolume, let subfolder = preset.destinationSubfolder else {
            throw BenchError.runFailed("the preset was not saved")
        }
        let catalog = try Catalog(at: local.appending(path: "catalogs/\(id.uuidString).sqlite"))
        let source = try await catalog.sources()[0]
        let name = try RelativePath(source.folderName)
        let copies = try await catalog.openEntries(of: source.id).map(\.version).filter { $0.kind == .file }
        let pool = IOThreadPool(name: "bench verification", threads: threads)
        let store = try await pool.run { [target] _ in
            try DestinationStore.open(
                at: DestinationAddress(folder: target.data, subfolder: RelativePath(subfolder), volume: volume), expecting: id, avoiding: [])
        }
        let damaged = try await withThrowingTaskGroup(of: Int.self) { group in
            for thread in 0..<threads {
                group.addTask {
                    try await pool.run { job in
                        try stride(from: thread, to: copies.count, by: threads).count { index in
                            try !store.holds(copies[index], at: .current(name.appending(copies[index].path)), checkpoint: job.checkpoint)
                        }
                    }
                }
            }
            return try await group.reduce(0, +)
        }
        return (copies.count, damaged)
    }
}

extension String {
    fileprivate var removingLastSlash: String { hasSuffix("/") ? String(dropLast()) : self }
}
