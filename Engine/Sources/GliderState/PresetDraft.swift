import Foundation
import GliderEngine

extension Preset {
    /// Leaves out one item. An exception for the same item would win, so it goes.
    mutating func exclude(_ path: RelativePath) {
        exceptions.removeAll { $0 == path }
        if let index = rules.firstIndex(where: { $0.kind == .path(path) }) {
            rules[index].isEnabled = true
        } else {
            rules.append(Rule(kind: .path(path)))
        }
    }
}

/// A preset while the user edits it. Nothing is saved before `result`.
public struct PresetDraft: Sendable {
    public var preset: Preset
    private let original: Preset?

    public enum Issue: Hashable, Sendable {
        case noName, noSources, noDestination
        /// Two sources contain the same files. Both have their names.
        case overlap(String, String)
        /// The destination lies in a source or the other way round.
        case destinationInSource(String)
        case other(Preset.Problem)
    }

    /// What saving means for backups that exist already.
    public enum Consequence: Hashable, Sendable {
        /// Another place starts a new backup set. The old one stays where it is.
        case newDestination
        /// Earlier states need the versioned strategy, so another one starts a new backup set.
        case newStrategy
    }

    public init() {
        original = nil
        preset = Preset(name: "", sources: [], destination: FolderReference(bookmark: Data(), lastKnownPath: ""), strategy: .versioned)
    }

    public init(_ preset: Preset) {
        original = preset
        self.preset = preset
    }

    public var isNew: Bool { original == nil }

    /// Only a new preset can change between folders and photos. Its other settings start over with what fits.
    public var isPhotos: Bool {
        get { preset.photos != nil }
        set {
            guard isNew, newValue != isPhotos else { return }
            preset.sources = newValue ? [.init(photos: PhotoSettings())] : []
            // Photos that were deleted stay where they are, and no viewer finds folders with old versions.
            preset.strategy = newValue ? .incremental : .versioned
            preset.retention = Retention()
            preset.cloudMode = .saveSpace
            preset.includesCloudApps = nil
        }
    }

    public var savesAlbums: Bool {
        get { preset.photos.map { $0.albums != .none } ?? false }
        set {
            guard newValue != savesAlbums, let index = preset.sources.firstIndex(where: { $0.folder == nil }), var photos = preset.photos else { return }
            photos.albums = newValue ? .list : .none
            preset.sources[index].place = .photos(photos)
        }
    }
    public var hasDestination: Bool { !preset.destination.lastKnownPath.isEmpty }

    /// The backup set of this preset has states that only a versioned preset can keep.
    public var hasVersions = false

    // MARK: Folders

    public mutating func addSource(_ folder: URL) throws { try preset.addSource(folder) }
    public mutating func addSources(for folders: [CloudFolder]) throws { try preset.addSources(for: folders) }
    public mutating func removeSource(_ id: Preset.Source.ID) { preset.sources.removeAll { $0.id == id } }

    /// Keeps the name at the destination, so the backup goes on with the folder at its new place.
    public mutating func moveSource(_ id: Preset.Source.ID, to folder: URL) throws {
        guard let index = preset.sources.firstIndex(where: { $0.id == id }) else { return }
        preset.sources[index].folder = try FolderReference(to: folder)
    }

    /// Creates a source for a name that a backup already has.
    public mutating func setSource(named name: String, to folder: URL) throws {
        if let known = preset.sources.first(where: { $0.folderName == name }) { return try moveSource(known.id, to: folder) }
        try preset.sources.append(.init(folderName: name, folder: FolderReference(to: folder)))
    }

    /// Uses the folders of another Mac that are at the same place here, for all of these names without one.
    public mutating func setSources(named names: [String], from settings: SavedSettings, home: URL = .homeDirectory) throws {
        for name in names where !preset.sources.contains(where: { $0.folderName == name }) {
            if let folder = settings.folder(ofSource: name, home: home) { try setSource(named: name, to: folder) }
        }
    }

    public mutating func setDestination(_ folder: URL) throws {
        let reference = try FolderReference(to: folder)
        preset.destination = reference
        preset.destinationShare = ShareAddress(of: folder)
        if let original, original.destination.lastKnownPath == reference.lastKnownPath {
            preset.destinationVolume = original.destinationVolume
        } else {
            preset.destinationVolume = try VolumeIdentity(of: folder)
        }
    }

    // MARK: Checks

    public var issues: [Issue] {
        var issues: [Issue] = []
        if preset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { issues.append(.noName) }
        // A preset that was connected to an existing backup can restore without any source.
        if preset.sources.isEmpty, original == nil { issues.append(.noSources) }
        if !hasDestination { issues.append(.noDestination) }
        for problem in preset.problems {
            if case .overlap(let outer, let inner) = problem {
                issues.append(.overlap(name(outer), name(inner)))
            } else {
                issues.append(.other(problem))
            }
        }
        if hasDestination {
            for source in preset.sources where isAffected(source) { issues.append(.destinationInSource(source.folderName)) }
        }
        return issues
    }

    private func name(_ id: Preset.Source.ID) -> String { preset.sources.first { $0.id == id }?.folderName ?? "" }

    /// Only the folder of this backup set must not be in a source. A source next to it is fine.
    private func isAffected(_ source: Preset.Source) -> Bool {
        let name = try! RelativePath("folder")
        let place = URL(filePath: preset.destination.lastKnownPath).appending(path: preset.destinationSubfolder ?? preset.suggestedSubfolder)
        guard let folder = source.folder else { return false }
        return !SourceOverlap.find(in: [URL(filePath: folder.lastKnownPath), place].map { ScanSource(name: name, url: $0) }).isEmpty
    }

    public var consequences: [Consequence] {
        guard let original, original.backupSetID != nil else { return [] }
        var found: [Consequence] = []
        if original.destination.lastKnownPath != preset.destination.lastKnownPath { found.append(.newDestination) }
        if original.strategy == .versioned || hasVersions, preset.strategy != .versioned { found.append(.newStrategy) }
        return found
    }

    /// Earlier states would go sooner than before.
    public var shortensRetention: Bool {
        guard let original, original.backupSetID != nil, consequences.isEmpty, let days = preset.retention.days else { return false }
        return original.retention.days.map { days < $0 } ?? true
    }

    /// The preset to save. `others` are the presets that must not share a folder with it.
    public func result(besides others: [Preset], now: Date = .now) -> Preset {
        var preset = preset
        preset.name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !consequences.isEmpty {
            preset.backupSetID = nil
            preset.destinationSubfolder = nil
        }
        guard preset.backupSetID == nil else { return preset }
        // Two backup sets in one folder are impossible, and the old one of this preset may still be there.
        let place = Self.place(of: preset)
        let isTaken = others.contains { $0.id != preset.id && Self.place(of: $0) == place }
            || original.map { $0.backupSetID != nil && Self.place(of: $0) == place } == true
        if isTaken { preset.destinationSubfolder = preset.suggestedSubfolder + " " + Self.stamp(now) }
        return preset
    }

    private static func place(of preset: Preset) -> String {
        (preset.destination.lastKnownPath + "/" + (preset.destinationSubfolder ?? preset.suggestedSubfolder)).lowercased()
            .precomposedStringWithCanonicalMapping
    }

    private static func stamp(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return format.string(from: date)
    }
}

extension Preset {
    /// The path of an item in one of the sources, as rules name it. Nothing for anything else.
    public func path(of item: URL) -> RelativePath? {
        let parts = item.resolvingSymlinksInPath().pathComponents
        for source in sources {
            guard let folder = source.folder.map({ URL(filePath: $0.lastKnownPath).resolvingSymlinksInPath().pathComponents }) else { continue }
            guard parts.count > folder.count, parts.starts(with: folder) else { continue }
            return try? RelativePath(([source.folderName] + parts.dropFirst(folder.count)).joined(separator: "/"))
        }
        return nil
    }
}
