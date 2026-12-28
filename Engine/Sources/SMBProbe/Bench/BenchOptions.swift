import Foundation

struct BenchOptions: Equatable {
    /// The whole test set. It is only scanned, unless a sample is as large.
    var files = 100_000
    /// Files the serial runs copy.
    var serialFiles = 300
    /// Files the parallel runs copy.
    var parallelFiles = 1_500
    var largeFiles = 2
    var largeMegabytes = 100
    var rounds = 3
    /// Empty for the automatic mode.
    var workers: Int?
    var seed: UInt64 = 1
    var output: URL?
    /// Only says how long it would take.
    var onlyEstimates = false
    /// Only removes what earlier runs could not.
    var onlyCleans = false

    static let usage = """
        usage: glider-dev bench <folder in "Glider Test"> [options]
          --files N            small files in the whole set, which is only scanned (100000)
          --serial-files N     small files that the runs with one worker copy (300)
          --parallel-files N   small files that the parallel runs copy (1500)
          --large-files N      large files, 0 for none (2)
          --large-mb N         size of each (100)
          --rounds N           how often everything is measured (3)
          --workers N          a fixed number for the parallel runs instead of the automatic mode
          --seed N             order of the settings
          --output FILE        writes the table to a file, too
          --estimate           only says how long this would take
          --clean              only removes folders of earlier runs that were killed
        """

    init() {}

    init(_ arguments: [String]) throws(OptionError) {
        var rest = arguments[...]
        while let name = rest.popFirst() {
            if name == "--estimate" { onlyEstimates = true; continue }
            if name == "--clean" { onlyCleans = true; continue }
            guard let value = rest.popFirst() else { throw .missingValue(name) }
            func number(_ range: ClosedRange<Int>) throws(OptionError) -> Int {
                guard let number = Int(value), range.contains(number) else { throw .invalidValue(name, value) }
                return number
            }
            switch name {
            case "--files": files = try number(1...1_000_000)
            case "--serial-files": serialFiles = try number(1...1_000_000)
            case "--parallel-files": parallelFiles = try number(1...1_000_000)
            case "--large-files": largeFiles = try number(0...100)
            case "--large-mb": largeMegabytes = try number(1...10_000)
            case "--rounds": rounds = try number(1...50)
            case "--workers": workers = try number(1...32)
            case "--seed": seed = UInt64(try number(0...Int.max))
            case "--output": output = URL(filePath: value)
            default: throw .unknown(name)
            }
        }
    }
}
