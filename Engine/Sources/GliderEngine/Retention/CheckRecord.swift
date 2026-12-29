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
        /// Empty as long as no run has tried to do something about it.
        var repair: Repair?
    }

    /// What a run did about a damaged or missing copy.
    enum Repair: String, Codable {
        /// There is a new copy, and nobody has read it yet.
        case done
        /// The new copy was damaged as well. Another one would hardly be better, and a backup every hour would
        /// go on and on.
        case failed
        /// Someone has changed the copy, so it stays. Each run looks whether it is still there.
        case refused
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

    /// The copies a run should make again if their originals are still the same.
    /// A preview does not promise it for a copy that was refused before.
    func toRepair(isPreview: Bool) -> [Catalog.Entry.ID: RestoreProblem] {
        Dictionary(findings.filter { $0.repair == nil || $0.repair == .refused && !isPreview }.map { ($0.entry, $0.reason) }) { $1 }
    }

    /// Brings in the results of a check. `isThorough` means that the user has asked for it, so failed repairs
    /// get another chance.
    mutating func replaceFindings(of checked: Set<Catalog.Entry.ID>, with problems: [IntegrityReport.Problem], isThorough: Bool) {
        let known = Dictionary(findings.map { ($0.entry, $0) }) { $1 }
        findings.removeAll { checked.contains($0.entry) }
        findings += problems.map { problem in
            let old = known[problem.version.id]
            let repair: Repair? = switch old?.repair {
            case .done, .failed: isThorough ? nil : .failed
            case .refused: problem.reason == .missing ? nil : .refused
            case nil: nil
            }
            // A repair that did not help is news.
            return Finding(entry: problem.version.id, reason: problem.reason, isSeen: old?.isSeen == true && old?.repair != .done, repair: repair)
        }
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

    /// Records what a run did.
    static func note(_ repairs: [Catalog.Entry.ID: Repair], in file: URL) throws {
        guard !repairs.isEmpty, var record = read(file) else { return }
        for index in record.findings.indices {
            if let repair = repairs[record.findings[index].entry] { record.findings[index].repair = repair }
        }
        try record.write(to: file)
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
    /// Why a backup does not simply make some of these copies again.
    public internal(set) var obstacles: [Catalog.Entry.ID: Obstacle] = [:]
    /// At least one of them is new to the user.
    public internal(set) var hasNews = false

    public enum Obstacle: Sendable {
        /// Its new copy was damaged as well.
        case damagedAgain
        /// Someone has changed the copy at the destination.
        case changedOutside
    }

    public init() {}

    /// From the local files only, so the destination may be away.
    public init(of id: UUID, catalogFolder: URL, _ catalog: Catalog) async throws {
        guard let record = CheckRecord.read(CheckRecord.file(for: id, in: catalogFolder)) else { return }
        (completedAt, roundStartedAt) = (record.completedAt, record.roundStartedAt)
        let all = try await catalog.checkEffort(after: 0), left = try await catalog.checkEffort(after: record.position)
        share = all > 0 ? 1 - Double(left) / Double(all) : 0
        let places = try await CopyPlaces(catalog)
        // A new copy counts as good until somebody has read it.
        for finding in record.findings where finding.repair != .done {
            // Gone if the version was removed since, because then nobody needs its copy.
            guard let entry = try await catalog.entry(finding.entry), entry.location != .removed else { continue }
            problems.append(.init(version: entry, path: places.fullPath(of: entry), reason: finding.reason))
            obstacles[entry.id] = switch finding.repair {
            case .failed: .damagedAgain
            case .refused: .changedOutside
            case .done, nil: nil
            }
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
