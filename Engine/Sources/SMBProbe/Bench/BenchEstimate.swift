import Foundation

/// How long a measurement will take on a NAS over Wi-Fi, from the numbers in docs/decisions/0002-smb.md.
struct BenchEstimate {
    struct Span: Equatable {
        var low = 0.0, high = 0.0

        static func + (a: Span, b: Span) -> Span { Span(low: a.low + b.low, high: a.high + b.high) }
        static func * (a: Span, factor: Double) -> Span { Span(low: a.low * factor, high: a.high * factor) }
        /// How long an amount takes at a rate that lies between two others.
        static func time(_ amount: Double, slowest: Double, fastest: Double) -> Span {
            Span(low: amount / fastest, high: amount / slowest)
        }
    }

    let copying: Span
    let verifying: Span
    let rest: Span
    let cleaning: Span
    var total: Span { copying + verifying + rest + cleaning }

    init(_ options: BenchOptions) {
        var copying = Span(), verifying = Span(), entries = 0
        for isParallel in [false, true] {
            for excluding in [false, true] {
                let amount = TestSet(count: isParallel ? options.parallelFiles : options.serialFiles).amount(excluding: excluding)
                copying = copying + Self.copying(files: amount.files, folders: amount.folders, isParallel: isParallel)
                // Never measured. Looking a file up, opening, reading and closing it are four short requests.
                verifying = verifying + (isParallel
                    ? .time(Double(amount.files), slowest: 30, fastest: 120) : .time(Double(amount.files), slowest: 8, fastest: 25))
                entries += amount.files + amount.folders
            }
        }
        let megabytes = Double(options.largeFiles * options.largeMegabytes) * 2
        copying = copying + .time(megabytes, slowest: 7, fastest: 26)
        verifying = verifying + .time(megabytes, slowest: 7, fastest: 26)
        let settings = options.largeFiles > 0 ? 6.0 : 4.0, rounds = Double(options.rounds)
        self.copying = copying * rounds
        self.verifying = verifying * rounds
        // Creating a set, the journal, the end of both runs and the scan of the unchanged second one.
        rest = Span(low: 6, high: 20) * settings * rounds
        cleaning = .time(Double(entries) * rounds, slowest: 24, fastest: 40)
    }

    static func copying(files: Int, folders: Int, isParallel: Bool) -> Span {
        // The slowest parallel rate comes from a complete backup, the others from the probe.
        isParallel
            ? .time(Double(files), slowest: 7, fastest: 18) + .time(Double(folders), slowest: 9, fastest: 18)
            : .time(Double(files), slowest: 2.5, fastest: 3.5) + .time(Double(folders), slowest: 5, fastest: 11)
    }

    func lines(_ options: BenchOptions) -> [String] {
        func text(_ span: Span) -> String { "\(duration(span.low)) to \(duration(span.high))" }
        var lines = [
            "expected on a NAS over Wi-Fi, from docs/decisions/0002-smb.md: \(text(total))",
            "  copying \(text(copying)), verification \(text(verifying)) (never measured before), "
                + "second runs and overhead \(text(rest)), cleaning up \(text(cleaning))",
        ]
        let whole = TestSet(count: options.files).amount(excluding: false)
        for isParallel in [false, true] where (isParallel ? options.parallelFiles : options.serialFiles) < options.files {
            let time = Self.copying(files: whole.files, folders: whole.folders, isParallel: isParallel)
            lines.append("  not done: all \(whole.files) files \(isParallel ? "in parallel" : "with one worker") would take \(text(time)) once")
        }
        return lines
    }
}

func duration(_ seconds: Double) -> String {
    switch seconds {
    case ..<10: return "\(format(seconds)) s"
    case ..<120: return "\(Int(seconds.rounded())) s"
    case ..<7_200: return "\(Int((seconds / 60).rounded())) min"
    default:
        let minutes = Int((seconds / 60).rounded())
        return "\(minutes / 60) h \(minutes % 60) min"
    }
}
