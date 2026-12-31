import Foundation
import UniformTypeIdentifiers

/// What a photo preset leaves out. Whatever Photos does not tell about an item is no reason to leave it out.
public struct PhotoExclusions: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case videos
        /// ProRes, above all. Photos does not name the codec, and finding out would mean to download the video.
        case highDataRate
        /// The photo itself stays.
        case livePhotoMovies
        case screenshots
        case hidden
        case unselectedBurstPhotos
    }

    public enum RAW: String, Codable, Hashable, Sendable, CaseIterable {
        /// Only where the same photo is there as a JPEG or HEIC, too.
        case duplicates
        /// Photos that are nothing but RAW are left out completely.
        case all
    }

    public var kinds: Set<Kind>
    public var raw: RAW?
    /// Leaves out an item if one of its originals has more bytes.
    public var largerThan: Int64?

    public init(kinds: Set<Kind> = [], raw: RAW? = nil, largerThan: Int64? = nil) {
        self.kinds = kinds
        self.raw = raw
        self.largerThan = largerThan
    }

    public var isEmpty: Bool { kinds.isEmpty && raw == nil && largerThan == nil }
    var isValid: Bool { largerThan.map { $0 > 0 } ?? true }

    /// Bits per second. Apple's table for ProRes 422 HQ, which an iPhone records, starts at 176 million for HD with 24 pictures
    /// per second. HEVC in 4K with 30 has about 25 million.
    public static let highDataRate = 160_000_000.0

    private enum CodingKeys: String, CodingKey { case kinds, raw, largerThan }

    /// In a fixed order, so that the same settings always make the same file.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(kinds.sorted { $0.rawValue < $1.rawValue }, forKey: .kinds)
        try values.encodeIfPresent(raw, forKey: .raw)
        try values.encodeIfPresent(largerThan, forKey: .largerThan)
    }
}

/// Everything about an item that can be a reason to leave it out. Comes from the library, or from what the backup remembers.
struct PhotoTraits {
    var isHidden = false
    var isScreenshot = false
    var isUnselectedBurstPhoto = false
    /// The length then belongs to the edit and says nothing about the original.
    var isEdited = false
    var duration: Double?
    var files: [(key: PhotoRegistry.Key, size: Int64?)]
}

extension PhotoTraits {
    init(_ item: PhotoItem) {
        let files = PhotoNames.keys(of: item)
        self.init(
            isHidden: item.isHidden, isScreenshot: item.isScreenshot, isUnselectedBurstPhoto: item.isUnselectedBurstPhoto,
            isEdited: item.adjusted != nil || Self.isEdited(files.map(\.key)), duration: item.duration, files: files.map { ($0.key, $0.file.size) })
    }

    static func isEdited(_ keys: some Sequence<PhotoRegistry.Key>) -> Bool { keys.contains { $0.role.isEdited || $0.role == .editSteps } }
}

extension PhotoExclusions {
    enum Choice: Equatable {
        case nothing
        case files(Set<PhotoRegistry.Key>)
        /// Also everything that the backup has of this item from before.
        case everything

        func leavesOut(_ key: PhotoRegistry.Key) -> Bool {
            switch self {
            case .nothing: false
            case .files(let keys): keys.contains(key.owner)
            case .everything: true
            }
        }
    }

    /// The parts of an item that are left out. Never leaves only a remainder that nobody could look at.
    func choice(for photo: PhotoTraits) -> Choice {
        guard !isEmpty else { return .nothing }
        let originals = photo.files.filter(\.key.role.isOriginal), videos = originals.filter { $0.key.role == .video }
        if kinds.contains(.hidden) && photo.isHidden || kinds.contains(.screenshots) && photo.isScreenshot
            || kinds.contains(.unselectedBurstPhotos) && photo.isUnselectedBurstPhoto || kinds.contains(.videos) && !videos.isEmpty {
            return .everything
        }
        if let largerThan, originals.contains(where: { $0.size.map { $0 > largerThan } ?? false }) { return .everything }
        if kinds.contains(.highDataRate), !photo.isEdited, let duration = photo.duration, duration > 0,
           videos.contains(where: { Double($0.size ?? 0) * 8 / duration >= Self.highDataRate }) { return .everything }

        let stills = originals.filter { [.photo, .alternatePhoto].contains($0.key.role) }
        var left: Set<PhotoRegistry.Key> = []
        if kinds.contains(.livePhotoMovies), !stills.isEmpty {
            left.formUnion(photo.files.lazy.map(\.key).filter { [.pairedVideo, .editedPairedVideo, .editBasePairedVideo].contains($0.role) })
        }
        if let raw, raw == .all || stills.contains(where: { !$0.key.isRAW }) { left.formUnion(photo.files.lazy.map(\.key).filter(\.isRAW)) }
        if left.isEmpty { return .nothing }
        return originals.contains { $0.key.role != .pairedVideo && !left.contains($0.key) } ? .files(left) : .everything
    }
}

extension PhotoRegistry.Key {
    var isRAW: Bool { UTType(filenameExtension: fileExtension)?.conforms(to: .rawImage) == true }
}

extension Catalog {
    /// Full paths of everything in the backup that these exclusions leave out now, as far as the photos were in the library
    /// at the last backup. The copy of any other one may be the only one that is left.
    func files(leftOutBy exclusions: PhotoExclusions) throws -> Set<RelativePath> {
        guard !exclusions.isEmpty else { return [] }
        var sizes: [RelativePath: Int64] = [:]
        for source in try sources() {
            let name = try RelativePath(source.folderName)
            for entry in try openEntries(of: source.id) where entry.version.kind == .file { sizes[name.appending(entry.path)] = entry.version.size }
        }
        var found: Set<RelativePath> = []
        for photo in try photoRegistry().photos where photo.state == .present {
            // Only what is really there can take the place of a RAW file.
            let choice = exclusions.choice(for: PhotoLists.traits(of: photo, sizes))
            for (key, place) in photo.files where choice.leavesOut(key) { found.formUnion(place.both.map(\.fullPath)) }
        }
        return found
    }
}

extension Preset {
    /// Removes everything from the backup that this preset leaves out now.
    public func excludedFiles(profiles: [RuleProfile]) -> CleanupAction {
        photos.map { .excludedPhotos($0.exclusions) } ?? .excludedFiles(matcher(profiles: profiles))
    }
}
