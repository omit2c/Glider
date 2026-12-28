import Foundation

enum Check: String, CaseIterable { case small, large, operations, journal, times, behavior }
enum SmallFileMode: String, CaseIterable { case direct, staged, stagedFsync = "staged-fsync" }

/// `shared`: all workers write into one folder. `perWorker`: every worker has its own staging and target folder.
/// `mixed`: own staging folders, one shared target folder.
enum FolderLayout: String, CaseIterable { case shared, perWorker = "per-worker", mixed }

struct Options: Equatable {
    var checks = Check.allCases
    var modes: [SmallFileMode] = [.direct, .staged]
    var layouts: [FolderLayout] = [.shared, .perWorker]
    var workers = [1, 4, 8, 16, 32]
    var rounds = 3
    /// Longest time one small-file setting may run per round.
    var seconds = 6.0
    /// Most files one small-file setting may write per round.
    var files = 2000
    var largeMegabytes = 100
    var largeParallel = [1, 2, 3]
    var samples = 100
    /// Pause that lets cached attributes expire before values are read again.
    var wait = 45
    var seed: UInt64 = 1
    /// Which entries of `TimeOrders.orders` to test.
    var orders = Array(TimeOrders.orders.indices)

    static let usage = """
        smb-probe options:
          --checks small,large,operations,journal,times,behavior
          --modes direct,staged,staged-fsync   small-file modes
          --layouts shared,per-worker,mixed    one folder for all workers, or one each
          --workers 1,4,8,16,32                small-file worker counts
          --rounds N --seconds N --files N     rounds, and limits per setting and round
          --large-mb N --large-parallel 1,2,3
          --samples N                          repetitions per single operation
          --wait N                             seconds until cached attributes are read again
          --seed N                             order of the settings
          --orders 0,3,12                      which orders the times check compares
        """

    init() {}

    init(_ arguments: [String]) throws(OptionError) {
        var rest = arguments[...]
        while let name = rest.popFirst() {
            guard let value = rest.popFirst() else { throw .missingValue(name) }
            switch name {
            case "--checks": checks = try Self.names(value, name)
            case "--modes": modes = try Self.names(value, name)
            case "--layouts": layouts = try Self.names(value, name)
            case "--workers": workers = try Self.numbers(value, name, 1...64)
            case "--rounds": rounds = try Self.number(value, name, 1...50)
            case "--seconds": seconds = Double(try Self.number(value, name, 1...600))
            case "--files": files = try Self.number(value, name, 1...20_000)
            case "--large-mb": largeMegabytes = try Self.number(value, name, 1...1024)
            case "--large-parallel": largeParallel = try Self.numbers(value, name, 1...8)
            case "--samples": samples = try Self.number(value, name, 1...5000)
            case "--wait": wait = try Self.number(value, name, 0...600)
            case "--orders": orders = try Self.numbers(value, name, 0...TimeOrders.orders.count - 1)
            case "--seed": seed = UInt64(try Self.number(value, name, 0...Int.max))
            default: throw .unknown(name)
            }
        }
    }

    private static func names<T: RawRepresentable<String>>(_ value: String, _ option: String) throws(OptionError) -> [T] {
        var result: [T] = []
        for part in value.split(separator: ",", omittingEmptySubsequences: false) {
            guard let item = T(rawValue: String(part)) else { throw .invalidValue(option, String(part)) }
            result.append(item)
        }
        return result
    }

    private static func numbers(_ value: String, _ option: String, _ range: ClosedRange<Int>) throws(OptionError) -> [Int] {
        var result: [Int] = []
        for part in value.split(separator: ",", omittingEmptySubsequences: false) {
            result.append(try number(String(part), option, range))
        }
        return result
    }

    private static func number(_ value: String, _ option: String, _ range: ClosedRange<Int>) throws(OptionError) -> Int {
        guard let number = Int(value), range.contains(number) else { throw .invalidValue(option, value) }
        return number
    }
}

enum OptionError: Error, Equatable {
    case unknown(String), missingValue(String), invalidValue(String, String)
}
