import Foundation

/// How full a volume is.
public struct VolumeSpace: Codable, Hashable, Sendable {
    public var free: Int64
    public var total: Int64

    public init(free: Int64, total: Int64) { (self.free, self.total) = (free, total) }

    /// So little is left that the next larger backup may fail.
    var isAlmostFull: Bool { free < min(total / 20, 50_000_000_000) }
}

/// How the space at a destination has developed, measured after each backup. The file lies next to the catalog and
/// never leaves this Mac.
public struct SpaceHistory: Codable, Hashable, Sendable {
    public struct Sample: Codable, Hashable, Sendable {
        public var date: Date
        public var space: VolumeSpace
    }

    public enum Warning: Hashable, Sendable {
        case almostFull
        case fullIn(days: Int)
    }

    private static let day: TimeInterval = 86_400
    /// A new backup or a larger clean-up in the last few days says nothing about the weeks to come.
    private static let shortest = 14 * day, longest = 60 * day, fewest = 5, warnsBefore = 30

    /// Oldest first, one for each day.
    public private(set) var samples: [Sample] = []

    public init() {}

    public mutating func add(_ space: VolumeSpace, at date: Date, calendar: Calendar = .current) {
        samples.removeAll { $0.date >= date || $0.date < date - Self.longest || calendar.isDate($0.date, inSameDayAs: date) }
        samples.append(Sample(date: date, space: space))
    }

    /// The latest measurement, unless there is a newer one than here.
    public func warning(for now: Sample) -> Warning? {
        if now.space.isAlmostFull { return .almostFull }
        guard let growth, growth > 0 else { return nil }
        let days = Double(now.space.free) / growth
        return days < Double(Self.warnsBefore) ? .fullIn(days: max(1, Int(days))) : nil
    }

    /// Bytes per day. Without the largest single change, because one large folder or one clean-up is no trend.
    var growth: Double? {
        // Another size means another drive, or a server that was extended.
        let comparable = samples.filter { $0.space.total == samples.last!.space.total }
        guard comparable.count >= Self.fewest, comparable.last!.date.timeIntervalSince(comparable[0].date) >= Self.shortest else { return nil }
        var steps = zip(comparable, comparable.dropFirst()).map { (bytes: $0.space.free - $1.space.free, time: $1.date.timeIntervalSince($0.date)) }
        steps.remove(at: steps.indices.max { abs(steps[$0].bytes) < abs(steps[$1].bytes) }!)
        return Double(steps.reduce(0) { $0 + $1.bytes }) / (steps.reduce(0) { $0 + $1.time } / Self.day)
    }

    // MARK: File

    static func file(for id: UUID, in catalogFolder: URL) -> URL { catalogFolder.appending(path: "\(id.uuidString).sqlite.space") }

    static func read(_ file: URL) -> SpaceHistory? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SpaceHistory.self, from: $0) }
    }

    func write(to file: URL) throws { try JSONEncoder().encode(self).write(to: file, options: .atomic) }
}
