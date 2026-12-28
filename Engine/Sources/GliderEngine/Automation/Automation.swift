import Foundation

/// When Glider backs up by itself, and what has to be true for it.
public struct Automation: Codable, Hashable, Sendable {
    public var schedule: Schedule?
    /// Nothing before this counts as missed. Set when the user changes the schedule.
    public var since: Date?
    /// Makes up for a time at which Glider was not running or the Mac was asleep, once. An interval that has passed
    /// always counts.
    public var catchesUp = true
    /// With Glider as a login item, that is after logging in.
    public var startsAtLaunch = false
    /// The drive was connected, or the server can be reached again.
    public var startsOnConnect = false

    public var needsMainsPower = false
    /// Names of Wi-Fi networks. Empty for any network.
    public var wifiNetworks: [String] = []
    /// A cable counts as an allowed network.
    public var allowsWired = true
    /// What the destination needs to have free before a backup starts. Empty for no condition.
    public var minimumFreeSpace: Int64?

    public init() {}

    public var hasTrigger: Bool { schedule != nil || startsAtLaunch || startsOnConnect }

    public var isValid: Bool { (schedule?.isValid ?? true) && (minimumFreeSpace ?? 0) >= 0 }

    private enum CodingKeys: String, CodingKey {
        case schedule, since, catchesUp, startsAtLaunch, startsOnConnect, needsMainsPower, wifiNetworks, allowsWired, minimumFreeSpace
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schedule = try values.decodeIfPresent(Schedule.self, forKey: .schedule)
        since = try values.decodeIfPresent(Date.self, forKey: .since)
        catchesUp = try values.decodeIfPresent(Bool.self, forKey: .catchesUp) ?? true
        startsAtLaunch = try values.decodeIfPresent(Bool.self, forKey: .startsAtLaunch) ?? false
        startsOnConnect = try values.decodeIfPresent(Bool.self, forKey: .startsOnConnect) ?? false
        needsMainsPower = try values.decodeIfPresent(Bool.self, forKey: .needsMainsPower) ?? false
        wifiNetworks = try values.decodeIfPresent([String].self, forKey: .wifiNetworks) ?? []
        allowsWired = try values.decodeIfPresent(Bool.self, forKey: .allowsWired) ?? true
        minimumFreeSpace = try values.decodeIfPresent(Int64.self, forKey: .minimumFreeSpace)
    }

    // MARK: Schedule

    /// A timer may be a little late without that counting as missed.
    static let grace: TimeInterval = 10 * 60

    /// The time the schedule asks for after the last start. In the past if it is due or was missed.
    ///
    /// Several missed times give one start, because the next one counts from there.
    public func nextStart(after last: Date?, now: Date, calendar: Calendar) -> Date? {
        guard let schedule, schedule.isValid else { return nil }
        // A clock that was wrong for a while must not stop backups until the date it showed.
        var start = min(last ?? .distantPast, now)
        if case .every = schedule {
            if last == nil { return now }
        } else {
            start = max(start, min(since ?? now, now))
        }
        guard let next = schedule.next(after: start, calendar: calendar) else { return nil }
        guard !catchesUp, !schedule.isInterval, next < now - Self.grace else { return next }
        return schedule.next(after: now - Self.grace, calendar: calendar)
    }
}

public enum Schedule: Codable, Hashable, Sendable {
    /// Counted from the start of the last backup.
    case every(minutes: Int)
    /// Minutes after midnight, on days of the week as `Calendar` counts them, 1 for Sunday.
    case at(minutes: [Int], weekdays: Set<Int>)

    var isInterval: Bool { if case .every = self { true } else { false } }

    public var isValid: Bool {
        switch self {
        case .every(let minutes): minutes > 0
        case .at(let minutes, let weekdays):
            !minutes.isEmpty && !weekdays.isEmpty && minutes.allSatisfy { (0..<24 * 60).contains($0) } && weekdays.allSatisfy { (1...7).contains($0) }
        }
    }

    /// Times are those on the wall where the Mac is now. A time that is skipped in spring moves to the end of
    /// the gap, and one that comes twice in autumn counts the first time.
    func next(after date: Date, calendar: Calendar) -> Date? {
        switch self {
        case .every(let minutes): return date + Double(minutes) * 60
        case .at(let minutes, let weekdays):
            return weekdays.flatMap { day in
                minutes.compactMap { minute in
                    calendar.nextDate(
                        after: date, matching: DateComponents(hour: minute / 60, minute: minute % 60, second: 0, weekday: day),
                        matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward)
                }
            }.min()
        }
    }
}
