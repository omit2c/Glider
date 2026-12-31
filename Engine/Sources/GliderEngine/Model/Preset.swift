import Foundation

/// What to back up, where to and how.
///
/// `PresetStore.format` has to grow with every new field, because an older Glider would drop the field
/// when it saves. New fields are optional, so that older files stay readable.
public struct Preset: Codable, Hashable, Sendable, Identifiable {
    public struct Source: Codable, Hashable, Sendable, Identifiable {
        public let id: UUID
        /// Names the source at the destination and in the catalog, so it never changes.
        public let folderName: String
        public var place: Place

        public enum Place: Hashable, Sendable {
            case folder(FolderReference)
            /// The Photos library of the system.
            case photos(PhotoSettings)
        }

        /// Empty for photos, where setting it does nothing.
        public var folder: FolderReference? {
            get { if case .folder(let folder) = place { folder } else { nil } }
            set { if let newValue, case .folder = place { place = .folder(newValue) } }
        }

        public init(id: UUID = UUID(), folderName: String, folder: FolderReference) {
            self.id = id
            self.folderName = folderName
            place = .folder(folder)
        }

        static let photosName = "Photos"
        /// Where the photos are in a backup. A photo preset has other folders next to it, which only go with them.
        public static let photosFolder = try! RelativePath(photosName)

        public init(id: UUID = UUID(), photos: PhotoSettings) {
            self.id = id
            folderName = Self.photosName
            place = .photos(photos)
        }

        private enum Keys: String, CodingKey { case id, folderName, folder, photos }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(UUID.self, forKey: .id)
            folderName = try values.decode(String.self, forKey: .folderName)
            if let photos = try values.decodeIfPresent(PhotoSettings.self, forKey: .photos) { place = .photos(photos) } else {
                place = try .folder(values.decode(FolderReference.self, forKey: .folder))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(id, forKey: .id)
            try values.encode(folderName, forKey: .folderName)
            switch place {
            case .folder(let folder): try values.encode(folder, forKey: .folder)
            case .photos(let photos): try values.encode(photos, forKey: .photos)
            }
        }
    }

    /// Set if this preset backs up photos.
    public var photos: PhotoSettings? {
        get { sources.lazy.compactMap { if case .photos(let settings) = $0.place { settings } else { nil } }.first }
        // Changes nothing in other presets.
        set { if let newValue, let index = sources.firstIndex(where: { $0.folder == nil }) { sources[index].place = .photos(newValue) } }
    }

    public let id: UUID
    public var name: String
    public var sources: [Source]
    public var destination: FolderReference
    /// The volume of the destination when the user chose it. Without it, the first run accepts whatever
    /// is at the path, which could be the empty mount point of a missing drive.
    public var destinationVolume: VolumeIdentity?
    /// The folder of this preset below the destination. The first run picks one if it is empty.
    public var destinationSubfolder: String?
    /// Known after the first run. Another destination needs an empty value or that of its own set.
    public var backupSetID: UUID?
    public var strategy: Strategy
    public var retention = Retention()
    public var profileIDs: [RuleProfile.ID] = []
    /// Rules of this preset alone, in addition to the profiles.
    public var rules: [Rule] = []
    /// Paths that are backed up whatever the rules say. They start with the folder name of their source.
    @PathsAsText public var exceptions: [RelativePath] = []
    /// Files that may be missing from the backup without making it incomplete. They start with the folder
    /// name of their source. For a folder, everything below it is meant, too.
    @PathsAsText public var acceptedOmissions: [RelativePath] = []
    public var cloudMode = CloudMode.saveSpace
    /// How many bytes may come from iCloud at the same time. Empty for `defaultDownloadBudget`.
    public var downloadBudget: Int64?
    /// What downloads leave free on this Mac. Empty for `defaultFreeSpaceReserve`.
    public var freeSpaceReserve: Int64?
    public var concurrency = ConcurrencyLimits()
    public var suggestions = SuggestionThresholds()
    /// Folders that Glider does not suggest to exclude any more. They start with the folder name of their source.
    @PathsAsText public var ignoredSuggestions: [RelativePath] = []
    /// "All of iCloud Drive": folders of apps become sources as soon as Finder shows them.
    public var includesCloudApps: Bool?
    public var automation: Automation?
    /// How to connect the destination if it is on a server. Learned as soon as it is there.
    public var destinationShare: ShareAddress?
    /// Whether each backup reads a part of the copies again. Empty means yes.
    public var checksParts: Bool?
    /// For backups and checks. Empty for full speed.
    public var speedLimit: SpeedLimit?

    public init(id: UUID = UUID(), name: String, sources: [Source], destination: FolderReference, strategy: Strategy) {
        self.id = id
        self.name = name
        self.sources = sources
        self.destination = destination
        self.strategy = strategy
    }

    /// The rules as they are now, for one run.
    public func matcher(profiles: [RuleProfile]) -> RuleMatcher {
        let shared = profiles.filter { profileIDs.contains($0.id) }.flatMap(\.rules)
        return RuleMatcher(rules: shared + rules, exceptions: exceptions)
    }
}

/// A folder the user has chosen.
public struct FolderReference: Codable, Hashable, Sendable {
    /// Finds the folder after it was moved or renamed. In the sandbox, it also gives access to it.
    public var bookmark: Data
    /// With links resolved. For display and for finding overlaps.
    public var lastKnownPath: String

    public init(bookmark: Data, lastKnownPath: String) {
        self.bookmark = bookmark
        self.lastKnownPath = lastKnownPath
    }

    /// For a folder that exists. Can block.
    public init(to folder: URL) throws {
        self.init(bookmark: try folder.bookmarkData(options: Sandbox.creation), lastKnownPath: folder.resolvingSymlinksInPath().path)
    }
}

/// What a photo preset backs up besides the photos themselves, and which photos it leaves out.
public struct PhotoSettings: Codable, Hashable, Sendable {
    public enum Albums: String, Codable, Hashable, Sendable, CaseIterable {
        case none
        /// Which photos are in which album, for a later import.
        case list
        /// The list, and folders with copies of the photos.
        case folders
    }

    /// What becomes of photos that are hidden in Photos.
    public enum Hidden: String, Hashable, Sendable, CaseIterable {
        /// They are among the others.
        case included
        /// In a folder of their own, and in none of the folders for albums.
        case separate
        case excluded
    }

    /// How deep photos are sorted by their date.
    public enum Folders: String, Codable, Hashable, Sendable, CaseIterable {
        case year, month, day
    }

    public var albums: Albums
    public var includesShared: Bool
    /// Empty in presets from before 0.5, and for months.
    private var savedFolders: Folders?
    /// Only counts for photos that have no place in the backup yet.
    public var folders: Folders {
        get { savedFolders ?? .month }
        set { savedFolders = newValue == .month ? nil : newValue }
    }
    /// Empty in presets from before 0.5, and if it is not so.
    private var savedSeparatesHidden: Bool?
    /// Empty in presets from before 0.5, and if there are none.
    private var savedExclusions: PhotoExclusions?
    public var exclusions: PhotoExclusions {
        get { savedExclusions ?? PhotoExclusions() }
        set { savedExclusions = newValue.isEmpty ? nil : newValue }
    }

    /// Empty in presets from before 0.5, and if there are none.
    private var savedSidecars: Bool?
    /// XMP files next to the photos, for other apps.
    public var writesSidecars: Bool {
        get { savedSidecars == true }
        set { savedSidecars = newValue ? true : nil }
    }

    /// Says nothing about hidden photos that are left out.
    var separatesHidden: Bool { savedSeparatesHidden == true }
    /// To leave them out is an exclusion like all others.
    public var hidden: Hidden {
        get { exclusions.kinds.contains(.hidden) ? .excluded : separatesHidden ? .separate : .included }
        set {
            if newValue == .excluded { exclusions.kinds.insert(.hidden) } else {
                exclusions.kinds.remove(.hidden)
                savedSeparatesHidden = newValue == .separate ? true : nil
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case albums, includesShared
        case savedFolders = "folders"
        case savedExclusions = "exclusions"
        case savedSeparatesHidden = "separatesHidden"
        case savedSidecars = "sidecars"
    }

    public init(albums: Albums = .list, includesShared: Bool = false, exclusions: PhotoExclusions = PhotoExclusions()) {
        self.albums = albums
        self.includesShared = includesShared
        self.exclusions = exclusions
    }
}

public enum Strategy: String, Codable, Hashable, Sendable, CaseIterable {
    case mirror, incremental, versioned
}

public enum CloudMode: String, Codable, Hashable, Sendable, CaseIterable {
    /// Download what is missing and release it after the backup.
    case saveSpace
    /// Download what is missing and leave it on the Mac.
    case keepLocal
    /// Download nothing.
    case localOnly
}

/// How long deleted files and earlier states are kept. The last complete state always is.
public struct Retention: Codable, Hashable, Sendable {
    /// Empty means without limit.
    public var days: Int?

    public init(days: Int? = nil) { self.days = days }
}

/// How much work may be done at the same time. An empty value leaves the number to Glider, any other one
/// stays the same during the whole run.
public struct ConcurrencyLimits: Codable, Hashable, Sendable {
    public var smallCopies: Int?
    public var largeCopies: Int?
    public var downloads: Int?

    /// Used without a number from the user, measured over SMB. The automatic mode goes from 1 to the maximum.
    static let small = (start: 8, maximum: 16)
    static let large = (start: 1, maximum: 2)

    public init(smallCopies: Int? = nil, largeCopies: Int? = nil, downloads: Int? = nil) {
        self.smallCopies = smallCopies
        self.largeCopies = largeCopies
        self.downloads = downloads
    }
}

// MARK: Validation

extension Preset {
    public enum Problem: Hashable, Sendable {
        case unsafeFolderName(Source.ID)
        case unsafeSubfolder
        /// The same name, or one that differs only in letter case or Unicode form.
        case sameFolderName(Source.ID, Source.ID)
        /// The inner source would be backed up twice. Both are the same folder if their paths are equal.
        case overlap(outer: Source.ID, inner: Source.ID)
        /// Photos need a preset of their own.
        case photosWithOthers
        case invalidPhotoExclusions
        case invalidRetention
        case invalidConcurrency
        /// Budget or reserve.
        case invalidDownloadLimit
        case invalidAutomation
        case invalidSpeedLimit
    }

    public var problems: [Problem] {
        var found = sources.filter { !Self.isSafe(folderName: $0.folderName) }.map { Problem.unsafeFolderName($0.id) }
        var names: [[UInt8]: Source.ID] = [:]
        for source in sources {
            let name = SearchText.fold(Array(source.folderName.utf8))
            if let first = names[name] { found.append(.sameFolderName(first, source.id)) } else { names[name] = source.id }
        }
        // Only the location matters here, and an unsafe folder name has no `RelativePath`.
        let anyName = try! RelativePath("source")
        let folders = sources.compactMap { source in
            source.folder.map { (id: source.id, place: ScanSource(name: anyName, url: URL(filePath: $0.lastKnownPath))) }
        }
        found += SourceOverlap.find(in: folders.map(\.place)).map { .overlap(outer: folders[$0.outer].id, inner: folders[$0.inner].id) }
        if photos != nil, sources.count > 1 { found.append(.photosWithOthers) }
        if photos?.exclusions.isValid == false { found.append(.invalidPhotoExclusions) }
        if let subfolder = destinationSubfolder,
           !subfolder.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ Self.isSafe(folderName: String($0)) }) {
            found.append(.unsafeSubfolder)
        }
        if let days = retention.days, days < 1 { found.append(.invalidRetention) }
        let limits = [concurrency.smallCopies, concurrency.largeCopies, concurrency.downloads]
        if limits.contains(where: { $0.map { $0 < 1 } ?? false }) { found.append(.invalidConcurrency) }
        if let budget = downloadBudget, budget < 1 { found.append(.invalidDownloadLimit) }
        if let reserve = freeSpaceReserve, reserve < 0 { found.append(.invalidDownloadLimit) }
        if automation?.isValid == false { found.append(.invalidAutomation) }
        if speedLimit?.isValid == false { found.append(.invalidSpeedLimit) }
        return found
    }

    /// `Glider Backups` and the name of the preset, as far as it can be a folder name.
    public var suggestedSubfolder: String {
        let name = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "Glider Backups/" + (Self.isSafe(folderName: name) ? name : id.uuidString)
    }

    /// Stricter than for files inside a source, because Glider picks this name and it has to work on
    /// every kind of destination.
    static func isSafe(folderName name: String) -> Bool {
        guard let path = try? RelativePath(name), path.components.count == 1, name.utf8.count <= 255 else { return false }
        return !name.hasPrefix(".") && !name.hasSuffix(".") && !name.contains(":")
            && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
            && !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

// MARK: Coding

@propertyWrapper
public struct PathsAsText: Codable, Hashable, Sendable {
    public var wrappedValue: [RelativePath]

    public init(wrappedValue: [RelativePath]) { self.wrappedValue = wrappedValue }

    public init(from decoder: any Decoder) throws {
        wrappedValue = try [String](from: decoder).map { try RelativePath($0) }
    }

    public func encode(to encoder: any Encoder) throws {
        try wrappedValue.map { path in
            // Replacing invalid bytes would silently name another path.
            guard let text = String(validating: path.bytes, as: UTF8.self) else {
                throw EncodingError.invalidValue(path, .init(codingPath: encoder.codingPath, debugDescription: "Path is not UTF-8"))
            }
            return text
        }.encode(to: encoder)
    }
}

extension KeyedDecodingContainer {
    /// Presets of format 1 have fewer lists of paths. The compiler uses this for every `PathsAsText`.
    func decode(_ type: PathsAsText.Type, forKey key: Key) throws -> PathsAsText {
        try decodeIfPresent(type, forKey: key) ?? PathsAsText(wrappedValue: [])
    }
}

extension SuggestionThresholds: Codable {
    private enum Keys: String, CodingKey { case files, bytes, smallFiles, smallFileSize, depth, folderNames }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        try self.init(
            files: values.decode(Int.self, forKey: .files), bytes: values.decode(Int64.self, forKey: .bytes),
            smallFiles: values.decode(Int.self, forKey: .smallFiles),
            smallFileSize: values.decode(Int64.self, forKey: .smallFileSize),
            depth: values.decode(Int.self, forKey: .depth),
            folderNames: values.decode(Set<String>.self, forKey: .folderNames))
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        try values.encode(files, forKey: .files)
        try values.encode(bytes, forKey: .bytes)
        try values.encode(smallFiles, forKey: .smallFiles)
        try values.encode(smallFileSize, forKey: .smallFileSize)
        try values.encode(depth, forKey: .depth)
        try values.encode(folderNames.sorted(), forKey: .folderNames)
    }
}
