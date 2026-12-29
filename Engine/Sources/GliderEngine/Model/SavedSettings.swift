import Foundation

/// The settings of a preset as they lie next to its backup, so that another Mac can go on with them.
///
/// They name no destination, no server and no user. Folders below the home folder start with `~`, and other
/// folders are only named if they are on a volume. `docs/guide.md` tells the user what is in here.
public struct SavedSettings: Codable, Hashable, Sendable {
    let format: Int
    let backupSet: UUID
    /// Without a destination and without bookmarks.
    public let preset: Preset
    /// The profiles that the preset uses.
    public let profiles: [RuleProfile]

    package init(_ preset: Preset, profiles: [RuleProfile], backupSet: UUID, home: URL = .homeDirectory) {
        format = PresetStore.format
        self.backupSet = backupSet
        let sources = preset.sources.map { source in
            guard let folder = source.folder else { return source }
            let path = Self.portable(folder.lastKnownPath, home: home) ?? ""
            return Preset.Source(id: source.id, folderName: source.folderName, folder: FolderReference(bookmark: Data(), lastKnownPath: path))
        }
        var kept = Preset(
            id: preset.id, name: preset.name, sources: sources, destination: FolderReference(bookmark: Data(), lastKnownPath: ""),
            strategy: preset.strategy)
        kept.takeSettings(from: preset)
        // Says when the user has changed the schedule on the other Mac.
        kept.automation?.since = nil
        self.preset = kept
        self.profiles = profiles.filter { preset.profileIDs.contains($0.id) }
    }

    private static func portable(_ path: String, home: URL) -> String? {
        for home in [home.path, home.resolvingSymlinksInPath().path] {
            if path == home { return "~" }
            if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        }
        return path.hasPrefix("/Volumes/") ? path : nil
    }

    /// Where a source was on the other Mac, for display and to look there first.
    public func path(ofSource name: String) -> String? {
        preset.sources.first { $0.folderName == name }?.folder.map(\.lastKnownPath).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The same folder on this Mac, if there is one.
    public func folder(ofSource name: String, home: URL = .homeDirectory) -> URL? {
        guard let path = path(ofSource: name) else { return nil }
        let folder: URL
        if path == "~" { folder = home } else if path.hasPrefix("~/"), let rest = try? RelativePath(String(path.dropFirst(2))) {
            folder = home.appending(path: rest.description)
        } else if path.hasPrefix("/Volumes/"), let rest = try? RelativePath(String(path.dropFirst(1))) {
            folder = URL(filePath: "/").appending(path: rest.description)
        } else { return nil }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue ? folder : nil
    }
}

extension Preset {
    /// Everything that says how to back up, but not what, where to and under which name.
    public mutating func takeSettings(from other: Preset) {
        retention = other.retention
        profileIDs = other.profileIDs
        rules = other.rules
        exceptions = other.exceptions
        acceptedOmissions = other.acceptedOmissions
        cloudMode = other.cloudMode
        downloadBudget = other.downloadBudget
        freeSpaceReserve = other.freeSpaceReserve
        concurrency = other.concurrency
        suggestions = other.suggestions
        ignoredSuggestions = other.ignoredSuggestions
        includesCloudApps = other.includesCloudApps
        automation = other.automation
        checksParts = other.checksParts
        speedLimit = other.speedLimit
    }
}

extension DestinationStore {
    private static let settings = try! RelativePath(".glider/preset.json")

    /// Returns nothing if there are none that this version can read.
    func savedSettings() throws -> SavedSettings? {
        guard let data = try root.readAll(Self.settings), Self.format(of: data) ?? .max <= PresetStore.format,
              let settings = try? JSONDecoder().decode(SavedSettings.self, from: data), settings.backupSet == backupSet.id else { return nil }
        return settings
    }

    /// Takes effect at once, like a new catalog. Leaves alone what a newer Glider has written.
    func save(_ settings: SavedSettings) throws {
        try confirmClaim()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(settings)
        if let old = try root.readAll(Self.settings) {
            if old == data { return }
            if let format = Self.format(of: old), format > PresetStore.format { return }
        }
        let draft = try RelativePath(Self.settings.description + ".new")
        try root.remove(draft)
        try root.write(data, to: draft)
        try root.renameOver(draft, Self.settings)
        try flush()
    }

    private static func format(of data: Data) -> Int? {
        struct Header: Decodable { let format: Int }
        return try? JSONDecoder().decode(Header.self, from: data).format
    }
}

extension BackupSetLocation {
    /// The settings that the last backup has left at the destination. Can block.
    public func savedSettings() throws -> SavedSettings? { try openStore().savedSettings() }
}
