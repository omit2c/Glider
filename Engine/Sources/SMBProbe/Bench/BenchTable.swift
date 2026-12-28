import Foundation

struct BenchSetting: Hashable, Sendable {
    enum Load: Hashable, Sendable { case small, large }
    let load: Load
    let isParallel: Bool
    let excluding: Bool
}

/// One setting in one round.
struct BenchResult: Sendable {
    struct Run: Sendable {
        var files = 0
        var folders = 0
        var bytes: Int64 = 0
        var scan = 0.0
        var transfer = 0.0
        /// Opening the set before and tidying up after.
        var rest = 0.0

        var filesPerSecond: Double { transfer > 0 ? Double(files) / transfer : 0 }
        var megabytesPerSecond: Double { transfer > 0 ? Double(bytes) / 1e6 / transfer : 0 }
    }

    let setting: BenchSetting
    let round: Int
    var first = Run()
    var second = Run()
    var verification = 0.0
    var verifiedFiles = 0
    /// Copies whose contents were wrong. There must not be any.
    var damagedFiles = 0
    /// The smallest and the largest number of workers during the first run.
    var workers = 0...0
}

struct BenchTable {
    let options: BenchOptions
    let volume: String
    let results: [BenchResult]
    /// Seconds for a scan of the whole set, by whether the exclusions were on.
    let scans: [Bool: [Double]]
    let isComplete: Bool

    private static let settings = [
        BenchSetting(load: .small, isParallel: false, excluding: false), BenchSetting(load: .small, isParallel: true, excluding: false),
        BenchSetting(load: .small, isParallel: false, excluding: true), BenchSetting(load: .small, isParallel: true, excluding: true),
        BenchSetting(load: .large, isParallel: false, excluding: false), BenchSetting(load: .large, isParallel: true, excluding: false),
    ]

    private func of(_ setting: BenchSetting) -> [BenchResult] { results.filter { $0.setting == setting }.sorted { $0.round < $1.round } }

    private func sample(_ setting: BenchSetting) -> Int { setting.isParallel ? options.parallelFiles : options.serialFiles }

    private func name(_ setting: BenchSetting) -> String {
        switch (setting.load, setting.isParallel) {
        case (.small, false): "Small files, 1 worker"
        case (.small, true): "Small files, parallel"
        case (.large, false): "Large files, 1 at once"
        case (.large, true): "Large files, 2 at once"
        }
    }

    var text: String {
        var lines = ["# Speed of Glider", ""]
        if !isComplete { lines += ["**The measurement was stopped early.** The numbers are from what was finished until then.", ""] }
        lines += conditions + ["", "## Measured", ""] + measured + [""] + comparison
        lines += ["", "## Measured: scan of the whole set", ""] + wholeScan
        lines += ["", "## Extrapolated, not measured", ""] + extrapolated
        return lines.joined(separator: "\n") + "\n"
    }

    private var conditions: [String] {
        let folders = TestSet(count: options.files).amount(excluding: false).folders
        return [
            "- Destination: a volume of type \(volume).",
            "- Small files have 4 to 32 KB of random data, \(TestSet.filesPerFolder) in a folder, in folders up to "
                + "\(TestSet.deepest + 2) levels deep. Large files have \(options.largeMegabytes) MB.",
            "- With exclusions, the rule for `\(TestSet.excludedFolder)` leaves out about 60 percent of the small files.",
            "- **The runs with 1 worker copied a sample of \(options.serialFiles) small files, the parallel runs one of "
                + "\(options.parallelFiles).** The whole set of \(options.files) files in \(folders) folders was only scanned"
                + (max(options.serialFiles, options.parallelFiles) >= options.files ? ", except where the sample was as large." : "."),
            "- Every number is the median of up to \(options.rounds) rounds, with the lowest and highest in parentheses.",
            "- \"1 worker\" means one thread that copies and one that moves finished files to their place. The parallel runs "
                + (options.workers.map { "had \($0) of each." } ?? "started with 8 of each, and Glider adjusted the number."),
            "- Transfer includes creating folders, the journal and moving. Verification reads every copy back and compares its "
                + "SHA-256 with the catalog, with as many threads as the run had at the start. The Mac may have had some of the contents in memory.",
        ]
    }

    private func spread(_ values: [Double]) -> String { Summary(values)?.spread ?? "-" }

    private var measured: [String] {
        var lines = [
            "| Setting | Exclusions | Run | Files copied | Folders | Scan, s | Transfer, s | Files/s | MB/s | Before and after, s | Verification, s | Workers |",
            "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
        ]
        for setting in Self.settings {
            let results = of(setting)
            guard let any = results.first else { continue }
            func row(_ run: String, _ part: KeyPath<BenchResult, BenchResult.Run>, isFirst: Bool) -> String {
                let runs = results.map { $0[keyPath: part] }
                let workers = results.map(\.workers).reduce(any.workers) {
                    min($0.lowerBound, $1.lowerBound)...max($0.upperBound, $1.upperBound)
                }
                let cells = [
                    name(setting), setting.excluding ? "on" : "off", run, "\(runs[0].files)", "\(runs[0].folders)", spread(runs.map(\.scan)),
                    spread(runs.map(\.transfer)), isFirst ? spread(runs.map(\.filesPerSecond)) : "-",
                    isFirst ? spread(runs.map(\.megabytesPerSecond)) : "-", spread(runs.map(\.rest)),
                    isFirst ? spread(results.map(\.verification)) : "-",
                    isFirst ? (workers.count == 1 ? "\(workers.lowerBound)" : "\(workers.lowerBound) to \(workers.upperBound)") : "-",
                ]
                return "| " + cells.joined(separator: " | ") + " |"
            }
            lines += [row("first", \.first, isFirst: true), row("second, unchanged", \.second, isFirst: false)]
        }
        let damaged = results.reduce(0) { $0 + $1.damagedFiles }, verified = results.reduce(0) { $0 + $1.verifiedFiles }
        let again = results.reduce(0) { $0 + $1.second.files }
        lines += ["", "\(verified) copies were read back, \(damaged) of them were wrong. The second runs copied \(again) files."]
        return lines
    }

    /// Compared by time per file, because the samples differ in size, and within one round, so that a
    /// connection that gets faster or slower cancels out.
    private var comparison: [String] {
        var lines: [String] = []
        for excluding in [false, true] {
            func rates(_ isParallel: Bool) -> [Double?] {
                let results = of(BenchSetting(load: .small, isParallel: isParallel, excluding: excluding))
                return (1...options.rounds).map { round in results.first { $0.round == round }?.first.filesPerSecond }
            }
            guard let gain = Summary(speedups(rates(true), over: rates(false))) else { continue }
            let verdict = gain.median >= 3 ? "reaches" : "misses"
            lines.append(
                "- Small files, exclusions \(excluding ? "on" : "off"): parallel copied \(gain.spread) times as many files per second as 1 worker. "
                    + "That \(verdict) the target of 3.")
        }
        return lines.isEmpty ? ["No round has both a serial and a parallel run."] : lines
    }

    private var wholeScan: [String] {
        let set = TestSet(count: options.files)
        return ["| Exclusions | Files found | Scan and comparison with an empty catalog, s |", "| --- | --- | --- |"] + [false, true].map {
            "| \($0 ? "on" : "off") | \(set.amount(excluding: $0).files) | \(spread(scans[$0] ?? [])) |"
        }
    }

    private var extrapolated: [String] {
        var lines: [String] = []
        for setting in Self.settings where setting.load == .small && sample(setting) < options.files {
            guard let median = Summary(of(setting).map { $0.first.transfer }), let any = of(setting).first else { continue }
            let whole = TestSet(count: options.files).amount(excluding: setting.excluding)
            let factor = Double(whole.files + whole.folders) / Double(max(any.first.files + any.first.folders, 1))
            lines.append(
                "| \(name(setting)) | \(setting.excluding ? "on" : "off") | \(any.first.files) | \(whole.files) | "
                    + "\(duration(median.median * factor)) (\(duration(median.low * factor)) to \(duration(median.high * factor))) |")
        }
        guard !lines.isEmpty else { return ["Nothing. Every sample was as large as the whole set."] }
        return [
            "The transfer time of the sample, multiplied by how many times as many files and folders the whole set has. It assumes that "
                + "the speed stays the same for hours and that the automatic mode finds nothing better.", "",
            "| Setting | Exclusions | Files copied in the sample | Files in the whole set | Transfer of the whole set |", "| --- | --- | --- | --- | --- |",
        ] + lines
    }
}
