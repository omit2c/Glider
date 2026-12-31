import Foundation

/// The top folders that a photo preset fills through the catalog.
enum PhotoArea: Int, Sendable, CaseIterable {
    case photos = 0
    /// The lists, and files that would only get in the way next to the photos.
    case library = 1
    case shared = 2

    var name: RelativePath {
        switch self {
        case .photos: try! RelativePath(Preset.Source.photosName)
        case .library: try! RelativePath("Library")
        case .shared: try! RelativePath("Shared Albums")
        }
    }
}

/// Which item of the library has which files in the backup.
///
/// A path is chosen once and stays, whatever happens to the item. Only the folder for hidden photos can come in front of it. So this knows more than the catalog has entries:
/// also items that are not backed up yet, and those that are gone.
struct PhotoRegistry: Sendable {
    /// Finds the same file again at the next look.
    struct Key: Hashable, Sendable {
        let role: PhotoRole
        /// In lower case. An edit can turn a HEIC into a JPEG, and that is another file.
        let fileExtension: String
        /// Counts files that share everything else.
        let position: Int
    }

    struct Place: Hashable, Sendable {
        let area: PhotoArea
        /// Below the area.
        let path: RelativePath

        var fullPath: RelativePath { area.name.appending(path) }

        // MARK: Hidden photos

        private static let hidden = Array("Hidden/".utf8), other = Array("Other/".utf8), otherShared = Array("Other/\(PhotoArea.shared.name)/".utf8)

        /// What comes before the folder for hidden photos. Nothing for shared albums, where nobody can hide a photo.
        private var start: [UInt8]? {
            switch area {
            case .photos: []
            case .library: path.bytes.starts(with: Self.other) && !path.bytes.starts(with: Self.otherShared) ? Self.other : nil
            case .shared: nil
            }
        }

        /// The place of the same file in the folder for hidden photos.
        ///
        /// The registry only knows the usual place. So a photo can go back and forth, and an interrupted backup leaves
        /// nothing behind that has to be sorted out.
        var whenHidden: Place? {
            guard let start, let path = try? RelativePath(validating: start + Self.hidden + path.bytes.dropFirst(start.count)) else { return nil }
            return Place(area: area, path: path)
        }

        /// The usual place of the same file.
        var whenShown: Place {
            guard let start, path.bytes.dropFirst(start.count).starts(with: Self.hidden),
                  let path = try? RelativePath(validating: start + path.bytes.dropFirst(start.count + Self.hidden.count)) else { return self }
            return Place(area: area, path: path)
        }

        /// Where the file can be, if this is its usual place.
        var both: [Place] { [self] + (whenHidden.map { [$0] } ?? []) }
    }

    enum State: Int, Sendable {
        case present = 0
        /// Not in the library any more, and nobody knows why.
        case missing = 1
        case deleted = 2
    }

    struct Photo: Sendable {
        /// Empty until it is saved.
        var row: Int64?
        var id: String
        var cloudID: String?
        /// Where its files are, except for those of unknown types.
        var area = PhotoArea.photos
        /// Below the area: by date as the preset said then, or the shared album.
        let folder: String
        let stem: String
        var state = State.present
        /// What Photos said about it when it was last there, for the list of items.
        var details = Data()
        var files: [Key: Place] = [:]
        var isChanged = true
    }

    private(set) var photos: [Photo] = []
    private(set) var positions: [String: Int] = [:]
    /// From the last look at the library that was complete.
    var token: [UInt8]?

    init() {}

    init(_ photos: [Photo], token: [UInt8]?) {
        self.photos = photos
        self.token = token
        positions = Dictionary(photos.enumerated().map { ($1.id, $0) }) { first, _ in first }
    }

    subscript(id: String) -> Photo? { positions[id].map { photos[$0] } }

    mutating func add(_ photo: Photo) {
        positions[photo.id] = photos.count
        photos.append(photo)
    }

    mutating func change(at position: Int, _ body: (inout Photo) -> Void) {
        let old = photos[position].id
        body(&photos[position])
        photos[position].isChanged = true
        guard photos[position].id != old else { return }
        positions[old] = nil
        positions[photos[position].id] = position
    }

    mutating func setState(_ state: State, at position: Int) {
        if photos[position].state != state { change(at: position) { $0.state = state } }
    }
}

/// Counts photos and videos and not files. One of them counts as backed up once all of its files are.
public struct PhotoProgress: Hashable, Sendable {
    public var items: Int
    public var backedUp: Int
    public var left: Int { items - backedUp }

    public init(items: Int, backedUp: Int) {
        self.items = items
        self.backedUp = backedUp
    }
}

/// What the last backup says about the Hidden album.
public enum HiddenPhotos: Hashable, Sendable {
    /// There are none, or the album is locked.
    case none
    case found
    /// There were some, and all of them are gone without a word from Photos. So the album is most likely locked now.
    case disappeared
}

/// What a preview says about the library. Counts photos and videos and not files.
public struct PhotoCount: Hashable, Sendable {
    public var items: Int
    /// New ones, and those with a changed file.
    public var toCopy: Int
    /// Files that the preset leaves out. Without the size of those whose size Photos does not tell.
    public var excluded = ChangePlan.Total()

    public init(items: Int, toCopy: Int, excluded: ChangePlan.Total = .init()) {
        self.items = items
        self.toCopy = toCopy
        self.excluded = excluded
    }
}

extension Catalog {
    /// As the last run has left it. Empty for a backup without photos.
    public func photoProgress() throws -> PhotoProgress? {
        try database.query("SELECT items, backed_up FROM photo_library WHERE items IS NOT NULL AND backed_up IS NOT NULL") {
            PhotoProgress(items: Int($0.int(0)), backedUp: Int($0.int(1)))
        }.first
    }

    /// Full paths of copies whose photos are not in the library any more, although Photos has not said that they were deleted.
    /// Nothing is known about shared albums that the preset leaves out.
    public func missingPhotos(includesShared: Bool = true) throws -> [RelativePath] {
        let paths = try database.query("""
            SELECT photo_file.area, path FROM photo_file JOIN photo ON photo.id = photo_id WHERE state = \(PhotoRegistry.State.missing.rawValue)
            """) { row in
            guard let area = PhotoArea(rawValue: Int(row.int(0))) else { throw CatalogError.damaged("photo file") }
            return try (area: area, path: RelativePath(validating: row.blob(1)))
        }
        guard !paths.isEmpty else { return [] }
        var copies: Set<RelativePath> = []
        for source in try sources() {
            let name = try RelativePath(source.folderName)
            for entry in try openEntries(of: source.id) { copies.insert(name.appending(entry.path)) }
        }
        return paths.filter { includesShared || $0.area != .shared }
            .flatMap { PhotoRegistry.Place(area: $0.area, path: $0.path).both.map(\.fullPath) }.filter(copies.contains).sorted()
    }

    func save(_ progress: PhotoProgress) throws {
        try database.run("UPDATE photo_library SET items = ?, backed_up = ?", [Int64(progress.items), Int64(progress.backedUp)])
    }

    /// Whether the last backup has seen photos from the Hidden album. macOS does not tell apps that the album is locked.
    public func hiddenPhotos() throws -> HiddenPhotos {
        // As `PhotoLists` writes it. In a text, the quotation marks would look different.
        let states = try Set(database.query(#"SELECT DISTINCT state FROM photo WHERE instr(details, CAST('"isHidden":true' AS BLOB)) > 0"#) { Int($0.int(0)) })
        if states.contains(PhotoRegistry.State.present.rawValue) { return .found }
        return states.contains(PhotoRegistry.State.missing.rawValue) ? .disappeared : .none
    }

    /// Full paths of all files that the photo with this file ever had, with this one. Empty for anything else.
    func photoFiles(with path: RelativePath) throws -> [RelativePath] {
        guard let area = PhotoArea.allCases.first(where: { path.isInside($0.name) }), let below = path.belowSource else { return [] }
        let place = PhotoRegistry.Place(area: area, path: below).whenShown
        return try database.query(
            "SELECT area, path FROM photo_file WHERE photo_id IN (SELECT photo_id FROM photo_file WHERE area = ? AND path = ?) ORDER BY area, path",
            [Int64(area.rawValue), place.path.bytes]
        ) { row in
            guard let area = PhotoArea(rawValue: Int(row.int(0))) else { throw CatalogError.damaged("photo file") }
            return try PhotoRegistry.Place(area: area, path: RelativePath(validating: row.blob(1)))
        }.flatMap { $0.both.map(\.fullPath) }
    }

    /// Full paths of what iCloud did not deliver to the last run that got to its end.
    func failedDownloads() throws -> Set<RelativePath> {
        let names = try Dictionary(uniqueKeysWithValues: sources().map { ($0.id, $0.folderName) })
        let last = try database.query("SELECT max(id) FROM run WHERE is_backup = 1 AND status IN ('complete', 'omissions')") { $0.optionalInt(0) }.first ?? nil
        guard let last else { return [] }
        return try Set(omissions(in: last).compactMap { omission in
            guard omission.reason == RunReport.Reason.downloadStalled.code || omission.reason.hasPrefix("downloadFailed:") else { return nil }
            return try names[omission.sourceID].map { try RelativePath($0).appending(omission.path) }
        })
    }

    /// Empty for a backup without photos.
    func photoRegistry() throws -> PhotoRegistry {
        var files: [Int64: [PhotoRegistry.Key: PhotoRegistry.Place]] = [:]
        _ = try database.query("SELECT photo_id, role, extension, position, area, path FROM photo_file") { row in
            guard let area = PhotoArea(rawValue: Int(row.int(4))), let path = try? RelativePath(validating: row.blob(5)) else {
                throw CatalogError.damaged("photo \(row.int(0))")
            }
            let key = PhotoRegistry.Key(role: .init(rawValue: Int(row.int(1))), fileExtension: row.text(2), position: Int(row.int(3)))
            files[row.int(0), default: [:]][key] = .init(area: area, path: path)
        }
        let photos = try database.query("SELECT id, local_id, cloud_id, folder, stem, state, details, area FROM photo ORDER BY id") { row in
            guard let state = PhotoRegistry.State(rawValue: Int(row.int(5))), let area = PhotoArea(rawValue: Int(row.int(7))) else { throw CatalogError.damaged("photo \(row.int(0))") }
            return PhotoRegistry.Photo(
                row: row.int(0), id: row.text(1), cloudID: row.optionalText(2), area: area, folder: row.text(3), stem: row.text(4), state: state,
                details: Data(row.blob(6)), files: files[row.int(0)] ?? [:], isChanged: false)
        }
        return try PhotoRegistry(photos, token: database.query("SELECT token FROM photo_library") { $0.optionalBlob(0) }.first ?? nil)
    }

    /// By the identifiers on this Mac.
    func save(cloudIDs: [String: String]) throws {
        try database.transaction {
            for (id, cloudID) in cloudIDs { try database.run("UPDATE photo SET cloud_id = ? WHERE local_id = ?", [cloudID, id]) }
        }
    }

    /// Saves what has changed, all of it or nothing.
    func save(_ registry: PhotoRegistry) throws {
        try database.transaction {
            let changed = registry.photos.filter(\.isChanged)
            // An identifier may pass from one item to another, for example when the library was repaired twice.
            for photo in changed { if let row = photo.row { try database.run("UPDATE photo SET local_id = 'moving ' || id WHERE id = ?", [row]) } }
            for photo in changed {
                let row: Int64
                if let known = photo.row {
                    row = known
                    try database.run(
                        "UPDATE photo SET local_id = ?, cloud_id = ?, state = ?, details = ? WHERE id = ?",
                        [photo.id, photo.cloudID, Int64(photo.state.rawValue), Array(photo.details), known])
                } else {
                    row = try database.query(
                        "INSERT INTO photo (local_id, cloud_id, area, folder, stem, state, details) VALUES (?, ?, ?, ?, ?, ?, ?) RETURNING id",
                        [photo.id, photo.cloudID, Int64(photo.area.rawValue), photo.folder, photo.stem, Int64(photo.state.rawValue), Array(photo.details)]) { $0.int(0) }[0]
                }
                for (key, place) in photo.files {
                    try database.run(
                        """
                        INSERT INTO photo_file (photo_id, role, extension, position, area, path) VALUES (?, ?, ?, ?, ?, ?)
                        ON CONFLICT (photo_id, role, extension, position) DO NOTHING
                        """,
                        [row, Int64(key.role.rawValue), key.fileExtension, Int64(key.position), Int64(place.area.rawValue), place.path.bytes])
                }
            }
            try database.run("INSERT INTO photo_library (id, token) VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET token = excluded.token", [registry.token])
        }
    }
}
