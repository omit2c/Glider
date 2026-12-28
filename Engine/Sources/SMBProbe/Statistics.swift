import Foundation

struct Summary: Equatable {
    let count: Int
    let median: Double
    let low: Double
    let high: Double
    let p95: Double

    init?(_ values: [Double]) {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        count = sorted.count
        low = sorted[0]
        high = sorted[sorted.count - 1]
        median = Summary.quantile(0.5, ofSorted: sorted)
        p95 = Summary.quantile(0.95, ofSorted: sorted)
    }

    /// Linear interpolation between the two nearest values.
    static func quantile(_ q: Double, ofSorted sorted: [Double]) -> Double {
        let position = q * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, sorted.count - 1)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
    }

    /// "median (low to high)", used for rates over rounds.
    var spread: String { "\(format(median)) (\(format(low)) to \(format(high)))" }

    /// "median, p95", used for latencies.
    var latency: String { "median \(format(median)) ms, p95 \(format(p95)) ms, max \(format(high)) ms, n=\(count)" }
}

func format(_ value: Double) -> String { String(format: abs(value) < 10 ? "%.2f" : "%.1f", value) }

/// Compares each round with the baseline of the same round, so drift between rounds cancels out.
/// Rounds in which either side is missing are left out.
func speedups(_ rates: [Double?], over baseline: [Double?]) -> [Double] {
    zip(rates, baseline).compactMap { rate, base in
        guard let rate, let base, base > 0 else { return nil }
        return rate / base
    }
}
