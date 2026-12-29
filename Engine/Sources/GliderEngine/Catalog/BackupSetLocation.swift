import Foundation

/// Where one backup set and its catalog are, for everything that is not a backup run.
public struct BackupSetLocation: Hashable, Sendable {
    public let id: UUID
    public let destination: DestinationAddress
    /// On a local disk. Holds one catalog per backup set, as for `RunCoordinator`.
    public let catalogFolder: URL

    public init(id: UUID, destination: DestinationAddress, catalogFolder: URL) {
        self.id = id
        self.destination = destination
        self.catalogFolder = catalogFolder
    }

    /// The backup set of a preset that has run before. Reads the disk, which can block.
    public init(_ preset: Preset, catalogFolder: URL) throws {
        guard let id = preset.backupSetID else { throw DestinationError.noBackupSet }
        let folder = preset.destination.locate()
        let address = try DestinationAddress(
            folder: folder, subfolder: RelativePath(preset.destinationSubfolder ?? preset.suggestedSubfolder),
            volume: preset.destinationVolume ?? VolumeIdentity(of: folder))
        self.init(id: id, destination: address, catalogFolder: catalogFolder)
    }

    /// Looks for a backup set in a folder, for example on a new Mac without a preset. Can block.
    public static func find(at destination: DestinationAddress, catalogFolder: URL) throws -> BackupSetLocation? {
        try DestinationStore.find(at: destination).map {
            BackupSetLocation(id: $0.id, destination: destination, catalogFolder: catalogFolder)
        }
    }

    var catalogFile: URL { catalogFolder.appending(path: "\(id.uuidString).sqlite") }
    var checkRecord: URL { CheckRecord.file(for: id, in: catalogFolder) }

    /// Fails if this Mac has no catalog. An empty one in its place would claim that nothing is backed up.
    public func openCatalog() throws -> Catalog {
        guard FileManager.default.fileExists(atPath: catalogFile.path) else { throw RunFailure.missingCatalog }
        return try Catalog(at: catalogFile)
    }

    func openStore() throws -> DestinationStore {
        try DestinationStore.open(at: destination, expecting: id, avoiding: [])
    }

    /// Keeps backup runs, cleanups and imports of this set apart. All of them change something.
    func lockForWriting() throws -> RunLock { try RunLock(catalogFile.appendingPathExtension("lock")) }

    /// Held by everything that reads copies for a long time. Backup runs do not ask for it, because they keep
    /// what they replace or can be noticed. A cleanup would delete what is about to be read.
    func lockForReading() throws -> RunLock { try RunLock(readers, isShared: true) }
    func lockOutReaders() throws -> RunLock { try RunLock(readers) }

    private var readers: URL { catalogFile.appendingPathExtension("readers") }
}

/// Finds the place of a version, from the names in the catalog.
struct CopyPlaces: Sendable {
    var runs: [Catalog.Run.ID: String]
    var sources: [Catalog.Source.ID: RelativePath]

    init(_ catalog: Catalog) async throws {
        runs = try await Dictionary(uniqueKeysWithValues: catalog.runsByFolder().map { ($1.id, $0) })
        sources = try await Dictionary(uniqueKeysWithValues: catalog.sources().map { ($0.id, try RelativePath($0.folderName)) })
    }

    /// Starts with the name of the source, as in `Current`.
    func fullPath(of entry: Catalog.Entry) -> RelativePath { sources[entry.sourceID]!.appending(entry.path) }

    /// Returns nothing if the contents are gone.
    func place(of entry: Catalog.Entry) -> DestinationPlace? { place(entry.location, fullPath(of: entry)) }

    func place(_ location: Catalog.Location, _ path: RelativePath) -> DestinationPlace? {
        switch location {
        case .current: .current(path)
        case .versions(let run): .versions(run: runs[run]!, path)
        case .deleted(let run): .deleted(run: runs[run]!, path)
        case .removed: nil
        }
    }
}

extension DestinationStore {
    /// True if a place holds exactly this copy under exactly this name, judged by size and time. `reading`
    /// compares the contents, too.
    func has(
        _ version: Catalog.Version, at place: DestinationPlace, reading: Bool = false, checkpoint: () throws -> Void
    ) throws -> Bool {
        try checkpoint()
        if reading { return try holds(version, at: place, checkpoint: checkpoint) }
        guard let known = version.destination, try look(at: place)?.matches(known) == true else { return false }
        if isCaseSensitive { return true }
        // Without this, `Case.txt` would be found where `CASE.txt` is now.
        let path = try path(place)
        guard let name = root.nameOnDisk(path) else { return true }
        return String(decoding: name, as: UTF8.self) == String(decoding: path.name, as: UTF8.self)
    }
}
