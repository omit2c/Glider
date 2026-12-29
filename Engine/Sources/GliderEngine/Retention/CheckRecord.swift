import Foundation

/// Which copies of a backup set were read again lately, and what was wrong with them.
///
/// The copies are read in the order of their entries, a part after each backup, so that a round takes about
/// a month. New versions have higher numbers and come at the end. The record lies next to the catalog and
/// never leaves this Mac. Without it, a round starts over.
struct CheckRecord: Codable, Hashable {
    struct Finding: Codable, Hashable {
        let entry: Catalog.Entry.ID
        let reason: RestoreProblem
        /// The user knows and does not want to be warned any more.
        var isSeen = false
    }

    /// Every copy up to this one was read in this round.
    private(set) var position: Catalog.Entry.ID = 0
    private(set) var roundStartedAt: Date
    /// When something was read, or when the first part would have been.
    private(set) var lastPartAt: Date
    /// When the last round ended.
    private(set) var completedAt: Date?
    var findings: [Finding] = []

    init(now: Date) {
        // As if there had been a backup every day, so that the first part is an ordinary one.
        roundStartedAt = now - 86_400
        lastPartAt = roundStartedAt
    }

    /// How much of the rest is due by now, from 0 to 1. After a longer time without a backup, it is more.
    func share(at now: Date, period: TimeInterval) -> Double {
        let left = roundStartedAt.addingTimeInterval(period).timeIntervalSince(lastPartAt)
        let elapsed = max(0, now.timeIntervalSince(lastPartAt))
        return elapsed >= left ? 1 : elapsed / left
    }

    mutating func advance(to entry: Catalog.Entry.ID, at now: Date) {
        position = max(position, entry)
        lastPartAt = now
    }

    mutating func startOver() { position = 0 }

    mutating func completeRound(at now: Date) {
        position = 0
        (roundStartedAt, lastPartAt, completedAt) = (now, now, now)
    }

    // MARK: File

    static func file(for id: UUID, in catalogFolder: URL) -> URL { catalogFolder.appending(path: "\(id.uuidString).sqlite.checked") }

    static func read(_ file: URL) -> CheckRecord? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(CheckRecord.self, from: $0) }
    }

    func write(to file: URL) throws { try JSONEncoder().encode(self).write(to: file, options: .atomic) }
}

/// What this Mac knows about the condition of the copies.
public struct BackupHealth: Sendable {
    /// By then, every copy had been read again.
    public internal(set) var completedAt: Date?
    /// The round under way, and how much of it is done, from 0 to 1. Empty before the first check.
    public internal(set) var roundStartedAt: Date?
    public internal(set) var share = 0.0
    /// Versions that could not be restored when they were last read, by path.
    public internal(set) var problems: [IntegrityReport.Problem] = []
    /// At least one of them is new to the user.
    public internal(set) var hasNews = false

    public init() {}

    /// From the local files only, so the destination may be away.
    public init(of id: UUID, catalogFolder: URL, _ catalog: Catalog) async throws {
        guard let record = CheckRecord.read(CheckRecord.file(for: id, in: catalogFolder)) else { return }
        (completedAt, roundStartedAt) = (record.completedAt, record.roundStartedAt)
        let all = try await catalog.checkEffort(after: 0), left = try await catalog.checkEffort(after: record.position)
        share = all > 0 ? 1 - Double(left) / Double(all) : 0
        let places = try await CopyPlaces(catalog)
        for finding in record.findings {
            // Gone if the version was removed since, because then nobody needs its copy.
            guard let entry = try await catalog.entry(finding.entry), entry.location != .removed else { continue }
            problems.append(.init(version: entry, path: places.fullPath(of: entry), reason: finding.reason))
            if !finding.isSeen { hasNews = true }
        }
        problems.sort { ($0.path, $0.version.id) < ($1.path, $1.version.id) }
    }

    /// The user knows about all problems found so far.
    public static func markSeen(of id: UUID, catalogFolder: URL) throws {
        let file = CheckRecord.file(for: id, in: catalogFolder)
        guard var record = CheckRecord.read(file) else { return }
        for index in record.findings.indices { record.findings[index].isSeen = true }
        try record.write(to: file)
    }
}

extension Catalog {
    /// Opening a file takes about as long as reading this many bytes over a network.
    static let effortPerCopy: Int64 = 256 << 10

    static func checkEffort(of entry: Entry) -> Int64 { effortPerCopy + (entry.version.kind == .file ? max(entry.version.size, 0) : 0) }

    /// How much work it is to read the copies of all entries after this one.
    func checkEffort(after position: Entry.ID) throws -> Int64 {
        try database.query("""
            SELECT ifnull(sum(CASE kind WHEN 0 THEN max(size, 0) ELSE 0 END), 0) + ? * count(*)
            FROM entry WHERE area <> 3 AND kind <> 1 AND id > ?
            """, [Self.effortPerCopy, position]) { $0.int(0) }[0]
    }

    /// The next copies in the order of their entries, as many as fit into this effort.
    func copies(after position: Entry.ID, effort: Int64) throws -> [Entry] {
        var found: [Entry] = [], left = effort, last = position
        while true {
            let page = try database.query("""
                SELECT \(Entry.columns) FROM entry WHERE area <> 3 AND kind <> 1 AND id > ? ORDER BY id LIMIT 1024
                """, [last], map: Entry.init)
            for entry in page {
                left -= Self.checkEffort(of: entry)
                guard left >= 0 else { return found }
                found.append(entry)
            }
            guard let end = page.last else { return found }
            last = end.id
        }
    }
}
