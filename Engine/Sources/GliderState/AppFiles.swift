import Foundation
import GliderEngine
import Synchronization

/// Where Glider keeps its own files on this Mac. Everything here can block, but only on the local disk.
struct AppFiles: Sendable {
    let folder: URL

    var presets: PresetStore { PresetStore(folder: folder.appending(path: "Presets")) }
    /// Shared with `glider-dev`.
    var catalogs: URL { folder.appending(path: "Catalogs", directoryHint: .isDirectory) }
    var profiles: URL { folder.appending(path: "profiles.json") }
    func attempt(_ id: Preset.ID) -> URL { folder.appending(path: "Attempts/\(id.uuidString).json") }

    /// Made up once, so that no hardware number ends up on a share.
    func macID() throws -> String {
        let file = catalogs.appending(path: "mac-id")
        if let known = try? String(contentsOf: file, encoding: .utf8), !known.isEmpty { return known }
        let new = UUID().uuidString
        try FileManager.default.createDirectory(at: catalogs, withIntermediateDirectories: true)
        try new.write(to: file, atomically: true, encoding: .utf8)
        return new
    }
}

/// Changes to presets come from the user and from a run at the same time. Each change therefore starts from
/// what is on the disk, and only one happens at a time.
final class PresetFiles: Sendable {
    private let store: Mutex<PresetStore>
    init(_ store: PresetStore) { self.store = Mutex(store) }

    func load() throws -> PresetStore.Contents { try store.withLock { try $0.load() } }
    func save(_ preset: Preset) throws { try store.withLock { try $0.save(preset) } }
    func remove(_ id: Preset.ID) throws { try store.withLock { try $0.remove(id) } }

    /// The first run of a preset learns where its backup set is. Nothing else in the preset is its business.
    func savePlace(from preset: Preset) throws -> Preset {
        try store.withLock { store in
            guard var saved = try store.load().presets.first(where: { $0.id == preset.id }) else {
                throw PresetError.unreadable("removed")
            }
            saved.backupSetID = preset.backupSetID
            saved.destinationVolume = preset.destinationVolume
            saved.destinationSubfolder = preset.destinationSubfolder
            try store.save(saved)
            return saved
        }
    }
}

/// Rule profiles belong to all presets. A file holds what the user has changed.
struct ProfileFile {
    private struct Document: Codable {
        var format = 1
        var profiles: [RuleProfile]
    }

    let url: URL

    /// Built-in profiles come first and always have their current rules, also those that are newer than the
    /// file. Without a file, every rule is off.
    func load() throws -> [RuleProfile] {
        guard FileManager.default.fileExists(atPath: url.path) else { return RuleProfile.builtIn }
        let document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url))
        guard document.format == 1 else { throw PresetError.newerFormat(document.format) }
        let saved = Dictionary(document.profiles.map { ($0.id, $0) }) { first, _ in first }
        let builtIn = RuleProfile.builtIn.map { profile in saved[profile.id].map(profile.withChoices) ?? profile }
        let own = Set(builtIn.map(\.id))
        return builtIn + document.profiles.filter { !own.contains($0.id) }
    }

    func save(_ profiles: [RuleProfile]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(Document(profiles: profiles)).write(to: url, options: .atomic)
    }
}

extension RuleProfile {
    /// What matters for a backup.
    var activeRules: Set<Rule.Kind> { Set(rules.filter(\.isEnabled).map(\.kind)) }

    /// A built-in profile with what the user has changed about it, here or on another Mac.
    func withChoices(from changed: RuleProfile) -> RuleProfile {
        let states = Dictionary(changed.rules.map { ($0.id, $0.isEnabled) }) { first, _ in first }
        var profile = self
        let known = Set(rules.map(\.id))
        for index in rules.indices { profile.rules[index].isEnabled = states[rules[index].id] ?? false }
        profile.rules += changed.rules.filter { !known.contains($0.id) && !$0.id.hasPrefix(id + ".") }
        return profile
    }
}

/// How the last try to back up went. The catalog knows runs only once the destination was reached.
public struct Attempt: Codable, Hashable, Sendable {
    public enum Outcome: String, Codable, Sendable { case complete, omissions, failed, canceled }

    public var date: Date
    public var outcome: Outcome
    /// For the user, in the language of that time.
    public var message: String?
}

/// File calls that may hang on a dead server never run on the threads of Swift concurrency.
enum Blocking {
    private static let pool = IOThreadPool(name: "Glider app", threads: 4)
    private static let limit = Duration.seconds(60)

    static func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await pool.run(stallLimit: limit) { _ in try work() }
    }
}
