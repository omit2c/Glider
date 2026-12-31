import Foundation

/// What Glider needs from the Photos library. Nothing in here changes it.
///
/// All calls block and belong on an `IOThreadPool`.
public protocol PhotoLibrary: Sendable {
    /// Throws `PhotoError.noAccess` unless all of the library can be read. Never asks the user.
    func requireAccess() throws
    /// Marks this moment for `deletedItems(since:)`.
    func changeToken() throws -> Data
    /// Identifiers of all items that were deleted since then. Returns nothing if the library does not know, for example
    /// because the token has expired or comes from another library.
    func deletedItems(since token: Data) throws -> Set<String>?
    /// Every photo and video of the user's own library, once each.
    func items(_ body: (PhotoItem) throws -> Void) throws
    /// One item as it is now, or nothing if it is gone.
    func item(_ id: String) throws -> PhotoItem?
    /// The identifiers that stay the same on every Mac. Items without one are missing in the result. Slow.
    func cloudIdentifiers(of ids: [String]) throws -> [String: String]
    func albums() throws -> [PhotoAlbum]
    /// The albums that the user shares with others or that others share with the user. Hands out every photo and video in
    /// them. None of these is an item of the own library.
    func sharedAlbums(_ body: (PhotoItem) throws -> Void) throws -> [PhotoAlbum]
    /// False if the contents are only in iCloud. True as well if the library cannot tell without reading them. `read` finds
    /// out then.
    func isLocal(_ file: PhotoFile, of item: String) throws -> Bool
    /// Hands out the contents in pieces. Throws `PhotoError.onlyInICloud` if it would have to download them and may not.
    /// As long as nothing arrives, it calls `waiting` at least every second, with the time since the last sign of life. An
    /// error from `waiting` or `body` ends the request and is passed on. Throws `CloudBusy` if iCloud wants fewer requests.
    func read(
        _ file: PhotoFile, of item: String, downloading: Bool, waiting: (Duration) throws -> Void, _ body: (Data) throws -> Void
    ) throws
}

public enum PhotoError: Error, Hashable {
    /// Or access to some items only.
    case noAccess
    case onlyInICloud
    case missing
    /// Says what Photos answered, without any name.
    case failed(String)
}

public struct PhotoItem: Hashable, Sendable {
    /// Valid only on this Mac, and only until the library is repaired.
    public var id: String
    /// When it was taken, as Photos shows it.
    public var created: Date?
    public var added: Date?
    /// Where it was taken, in seconds from GMT.
    public var secondsFromGMT: Int?
    /// The date of the edit. Empty without one.
    public var adjusted: Date?
    public var latitude: Double?
    public var longitude: Double?
    public var isFavorite = false
    public var isHidden = false
    public var isScreenshot = false
    /// One of a burst that neither the user nor Photos has picked, and that does not stand for the burst either.
    public var isUnselectedBurstPhoto = false
    /// In seconds, and only for videos. If the video was cut, this is the length afterwards.
    public var duration: Double?
    public var caption: String?
    public var keywords: [String] = []
    public var files: [PhotoFile]

    public init(id: String, created: Date?, files: [PhotoFile]) {
        self.id = id
        self.created = created
        self.files = files
    }
}

/// One of the files that make up an item.
public struct PhotoFile: Hashable, Sendable {
    public var role: PhotoRole
    /// As Photos names it. For an original, the name that it was imported with.
    public var name: String
    /// Empty if Photos does not tell.
    public var size: Int64?
    /// Counts files of the same item that look exactly like this one, so that nobody mixes them up.
    public var twin = 0

    public init(role: PhotoRole, name: String, size: Int64?) {
        self.role = role
        self.name = name
        self.size = size
    }
}

/// What a file is for its item. The numbers are those of `PHAssetResourceType`, also the ones that Apple does not document.
public struct PhotoRole: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let photo = PhotoRole(rawValue: 1)
    public static let video = PhotoRole(rawValue: 2)
    public static let audio = PhotoRole(rawValue: 3)
    /// For example the JPEG next to a RAW file.
    public static let alternatePhoto = PhotoRole(rawValue: 4)
    public static let editedPhoto = PhotoRole(rawValue: 5)
    public static let editedVideo = PhotoRole(rawValue: 6)
    public static let editSteps = PhotoRole(rawValue: 7)
    public static let editBasePhoto = PhotoRole(rawValue: 8)
    /// The movie of a Live Photo.
    public static let pairedVideo = PhotoRole(rawValue: 9)
    public static let editedPairedVideo = PhotoRole(rawValue: 10)
    public static let editBasePairedVideo = PhotoRole(rawValue: 11)
    public static let editBaseVideo = PhotoRole(rawValue: 12)

    /// As it came from the camera. It never changes.
    var isOriginal: Bool { [.photo, .video, .audio, .alternatePhoto, .pairedVideo].contains(self) }
    var isEdited: Bool { [.editedPhoto, .editedVideo, .editedPairedVideo].contains(self) }

    /// For the lists in the backup.
    var name: String {
        switch self {
        case .photo: "photo"
        case .video: "video"
        case .audio: "audio"
        case .alternatePhoto: "alternate photo"
        case .editedPhoto: "edited photo"
        case .editedVideo: "edited video"
        case .editSteps: "edit steps"
        case .editBasePhoto: "photo before the edit"
        case .pairedVideo: "live photo video"
        case .editedPairedVideo: "edited live photo video"
        case .editBasePairedVideo: "live photo video before the edit"
        case .editBaseVideo: "video before the edit"
        case _ where isSidecar: "metadata"
        default: "type \(rawValue)"
        }
    }
}

public struct PhotoAlbum: Hashable, Sendable {
    public var id: String
    public var name: String
    /// The folders around it, the outermost first.
    public var folders: [String]
    /// In the order of the album.
    public var items: [String]
    public var isShared = false

    public init(id: String, name: String, folders: [String] = [], items: [String], isShared: Bool = false) {
        self.isShared = isShared
        self.id = id
        self.name = name
        self.folders = folders
        self.items = items
    }
}
