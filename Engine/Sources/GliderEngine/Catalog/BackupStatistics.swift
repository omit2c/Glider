import Foundation

/// What a catalog can tell about the files in a backup, for one backup or several together.
public struct BackupStatistics: Hashable, Sendable {
    /// One backup, whatever became of it.
    public struct Backup: Hashable, Sendable {
        public var startedAt: Date
        public var status: Catalog.Run.Status
        /// New and changed files.
        public var copied: ChangePlan.Total
    }

    /// The size of the newest state at some time.
    public struct Size: Hashable, Sendable {
        public var date: Date
        public var total: ChangePlan.Total
    }

    /// A file that stands out.
    public struct Item: Hashable, Sendable, Identifiable {
        /// Starts with the name of the source.
        public var path: RelativePath
        public var bytes: Int64
        /// When its contents were changed.
        public var modifiedAt: Date
        /// How often it was backed up, also counting versions that are gone by now.
        public var versions = 1
        /// Tells the same path in two backups apart. Empty until somebody combines them.
        public var owner: UUID?

        public var id: Self { self }
    }

    /// Oldest first. The current one is missing while it runs.
    public var backups: [Backup] = []
    /// After each backup that finished, oldest first.
    public var sizes: [Size] = []
    /// Files of the newest state.
    public var current = ChangePlan.Total()
    public var kinds: [FileCategory: ChangePlan.Total] = [:]
    /// By the year in which the files of the newest state were changed. Without files that have no real date.
    public var years: [Int: ChangePlan.Total] = [:]
    /// Hours in which at least one file was changed, of all versions, counted from January 1, 1970 in local time.
    /// Counting hours and not files keeps one unpacked archive from outweighing a year of work.
    public var activeHours: Set<Int> = []
    /// Files that are gone from the sources, and whose contents are not in any other file there.
    public var onlyInBackup = ChangePlan.Total()
    /// Files with the same contents as another one, without the first of each. Empty files do not count.
    public var duplicates = ChangePlan.Total()
    /// The files with the most versions, only those with more than one.
    public var mostChanged: [Item] = []
    public var largest: Item?
    public var oldest: Item?
    public var longestName: Item?

    public static let mostChangedLimit = 5

    public init() {}

    /// On how many days files were changed, by weekday (0 is Sunday) and hour.
    public var rhythm: [[Int]] {
        var days = Array(repeating: Array(repeating: 0, count: 24), count: 7)
        for hour in activeHours {
            let day = Int((Double(hour) / 24).rounded(.down))
            // January 1, 1970 was a Thursday.
            days[((day + 4) % 7 + 7) % 7][hour - day * 24] += 1
        }
        return days
    }

    public func owned(by owner: UUID) -> Self {
        var new = self
        for index in new.mostChanged.indices { new.mostChanged[index].owner = owner }
        new.largest?.owner = owner
        new.oldest?.owner = owner
        new.longestName?.owner = owner
        return new
    }

    /// A file that is in two backups counts twice, because there are two copies of it.
    public static func + (one: Self, other: Self) -> Self {
        var sum = one
        sum.backups = (one.backups + other.backups).sorted { $0.startedAt < $1.startedAt }
        sum.sizes = combined(one.sizes, other.sizes)
        sum.current += other.current
        sum.kinds.merge(other.kinds, uniquingKeysWith: +)
        sum.years.merge(other.years, uniquingKeysWith: +)
        sum.activeHours.formUnion(other.activeHours)
        sum.onlyInBackup += other.onlyInBackup
        sum.duplicates += other.duplicates
        sum.mostChanged = Array((one.mostChanged + other.mostChanged).sorted { $0.versions > $1.versions }.prefix(mostChangedLimit))
        sum.largest = [one.largest, other.largest].compactMap(\.self).max { $0.bytes < $1.bytes }
        sum.oldest = [one.oldest, other.oldest].compactMap(\.self).min { $0.modifiedAt < $1.modifiedAt }
        sum.longestName = [one.longestName, other.longestName].compactMap(\.self).max { $0.nameLength < $1.nameLength }
        return sum
    }

    /// Between two of its own backups, each one keeps its size.
    private static func combined(_ one: [Size], _ other: [Size]) -> [Size] {
        guard !one.isEmpty, !other.isEmpty else { return one + other }
        var last = (ChangePlan.Total(), ChangePlan.Total()), sizes: [Size] = []
        for (size, isFirst) in (one.map { ($0, true) } + other.map { ($0, false) }).sorted(by: { $0.0.date < $1.0.date }) {
            if isFirst { last.0 = size.total } else { last.1 = size.total }
            sizes.append(Size(date: size.date, total: last.0 + last.1))
        }
        return sizes
    }
}

extension BackupStatistics.Item {
    /// In characters.
    public var nameLength: Int { "\(path)".split(separator: "/").last?.count ?? 0 }
}

extension ChangePlan.Total {
    static func + (one: Self, other: Self) -> Self {
        Self(files: one.files + other.files, folders: one.folders + other.folders, bytes: one.bytes + other.bytes)
    }
}

extension Catalog {
    /// Goes through the whole catalog several times, which takes a moment for a large backup.
    public func statistics(timeZone: TimeZone = .current, now: Date = .now) throws -> BackupStatistics {
        // All queries see the same state, although a backup may be running.
        try database.execute("BEGIN")
        defer { try? database.execute("COMMIT") }

        // Glider writes new lists of photos with every backup, and nobody would call those their files.
        let hidden = try photoProgress() == nil ? nil : "\(PhotoArea.library.name)"
        let sources = try self.sources().filter { $0.folderName != hidden }
        let names = sources.reduce(into: [Source.ID: RelativePath]()) { $0[$1.id] = try? RelativePath($1.folderName) }
        let isFile = "kind = 0 AND source_id IN (\(names.keys.sorted().map(String.init).joined(separator: ", ")))"
        let isCurrent = "\(isFile) AND end_run IS NULL"
        func total(_ row: SQLiteRow, at column: Int32 = 0) -> ChangePlan.Total {
            .init(files: Int(row.int(column)), bytes: row.int(column + 1))
        }
        func item(_ row: SQLiteRow) throws -> BackupStatistics.Item {
            let path = try names[row.int(0)]!.appending(RelativePath(validating: Self.join(row.blob(1), row.blob(2))))
            return .init(path: path, bytes: row.int(3), modifiedAt: Date(milliseconds: row.int(4) / 1_000_000), versions: Int(row.int(5)))
        }
        let item5 = "source_id, parent, name, size, mtime_ns"

        var result = BackupStatistics()
        try addBackups(to: &result, isFile: isFile)

        // MARK: Kinds and names
        var types: [[UInt8]: ChangePlan.Total] = [:]
        _ = try database.query("SELECT name, size FROM entry WHERE \(isCurrent)") { row in
            types[FileCategory.fileExtension(of: row.blob(0)), default: .init()] += .init(files: 1, bytes: row.int(1))
        }
        for (type, total) in types {
            result.current += total
            result.kinds[FileCategory(fileExtension: String(decoding: type, as: UTF8.self)), default: .init()] += total
        }
        result.largest = try database.query("SELECT \(item5), 1 FROM entry WHERE \(isCurrent) ORDER BY size DESC, id LIMIT 1", map: item).first
        // Bytes first, because SQLite does not count characters of a blob. Enough of them to find the most characters.
        result.longestName = try database.query("""
            SELECT \(item5), 1 FROM entry WHERE \(isCurrent) ORDER BY length(name) DESC, id LIMIT 50
            """, map: item).max { $0.nameLength < $1.nameLength }

        // MARK: Dates
        let nanoseconds: Int64 = 1_000_000_000, quarter: Int64 = 900, start = Self.firstPlausibleDate
        // No date, the first day of old Windows drives, and the one that npm gives to all files.
        let isDated = """
            mtime_ns BETWEEN \(start * nanoseconds) AND \(now.milliseconds * 1_000_000) AND abs(mtime_ns) > \(86_400 * nanoseconds) \
            AND abs(mtime_ns - \(315_532_800 * nanoseconds)) > \(86_400 * nanoseconds) AND mtime_ns / \(nanoseconds) <> 499162500
            """
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var years: [Int: Int] = [:]
        // Every time zone differs from GMT by whole quarters of an hour, so this needs no date for each file.
        let quarters = try database.query("""
            SELECT (mtime_ns - \(start * nanoseconds)) / \(quarter * nanoseconds) AS part, ifnull(sum(end_run IS NULL), 0),
              ifnull(sum(CASE WHEN end_run IS NULL THEN size ELSE 0 END), 0)
            FROM entry WHERE \(isFile) AND \(isDated) GROUP BY part
            """) { (seconds: $0.int(0) * quarter + start, total: total($0, at: 1)) }
        for (seconds, total) in quarters {
            let date = Date(timeIntervalSince1970: Double(seconds))
            let local = Double(Int(seconds) + timeZone.secondsFromGMT(for: date))
            result.activeHours.insert(Int((local / 3_600).rounded(.down)))
            guard total.files > 0 else { continue }
            let day = Int((local / 86_400).rounded(.down)), year = years[day] ?? calendar.component(.year, from: date)
            years[day] = year
            result.years[year, default: .init()] += total
        }
        result.oldest = try database.query("""
            SELECT \(item5), 1 FROM entry WHERE \(isCurrent) AND \(isDated) ORDER BY mtime_ns, id LIMIT 1
            """, map: item).first

        // MARK: Versions and contents
        result.mostChanged = try database.query("""
            SELECT source_id, parent, name, size, mtime_ns, count(*), max(id) FROM entry WHERE \(isFile)
            GROUP BY source_id, parent, name HAVING count(*) > 1 ORDER BY 6 DESC, 7 DESC LIMIT \(BackupStatistics.mostChangedLimit)
            """, map: item)
        result.onlyInBackup = try database.query("""
            SELECT count(*), ifnull(sum(size), 0) FROM (
              SELECT max(id), sha256, size FROM entry WHERE \(isFile) AND area <> 3
              GROUP BY source_id, parent, name HAVING sum(end_run IS NULL) = 0
            ) WHERE size > 0 AND sha256 NOT IN (SELECT sha256 FROM entry WHERE \(isCurrent))
            """) { total($0) }[0]
        result.duplicates = try database.query("""
            SELECT ifnull(sum(copies - 1), 0), ifnull(sum((copies - 1) * size), 0) FROM (
              SELECT count(*) AS copies, size FROM entry WHERE \(isCurrent) AND size > 0 GROUP BY sha256 HAVING count(*) > 1
            )
            """) { total($0) }[0]
        return result
    }

    /// January 1, 1905. HFS starts in 1904, so that year is no date either.
    private static let firstPlausibleDate: Int64 = -2_051_222_400

    private func addBackups(to result: inout BackupStatistics, isFile: String) throws {
        func totals(_ column: String, _ condition: String) throws -> [Run.ID: ChangePlan.Total] {
            let rows = try database.query("""
                SELECT \(column), count(*), sum(size) FROM entry WHERE \(isFile) AND \(condition) GROUP BY \(column)
                """) { ($0.int(0), ChangePlan.Total(files: Int($0.int(1)), bytes: $0.int(2))) }
            return Dictionary(uniqueKeysWithValues: rows)
        }
        // A run that lost its connection may have replaced something twice. Only the last version counts.
        let new = try totals("first_run", "(end_run IS NULL OR end_run > first_run)")
        let gone = try totals("end_run", "end_run > first_run")
        var state = ChangePlan.Total()
        for run in try database.query("SELECT \(Run.columns) FROM run ORDER BY id", map: Run.init) {
            let added = new[run.id] ?? .init(), removed = gone[run.id] ?? .init()
            state += added
            state.files -= removed.files
            state.bytes -= removed.bytes
            guard run.isBackup, run.status != .running else { continue }
            result.backups.append(.init(startedAt: run.startedAt, status: run.status, copied: added))
            // The first backup can take several attempts, and what they got is not the size of anything.
            guard [.complete, .omissions].contains(run.status) else { continue }
            if state.files > 0 || !result.sizes.isEmpty { result.sizes.append(.init(date: run.startedAt, total: state)) }
        }
    }
}
