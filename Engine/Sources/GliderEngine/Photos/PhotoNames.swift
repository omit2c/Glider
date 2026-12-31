import CryptoKit
import Foundation

/// Chooses paths for photos. Names that were chosen once stay taken for good.
///
/// Two items never share a stem, even if their files would have different names. Viewers would take a photo and a movie
/// with the same stem for one Live Photo.
struct PhotoNames {
    /// Paths without their extension, folded, with the area in front.
    private var taken: Set<[UInt8]> = []
    private let folders: PhotoSettings.Folders
    private let timeZone: TimeZone

    /// `known` are paths in the backup, in case something is there that the registry does not know.
    init(
        _ registry: PhotoRegistry, known: [(area: PhotoArea, path: RelativePath)], folders: PhotoSettings.Folders = .month, timeZone: TimeZone = .current
    ) {
        self.folders = folders
        self.timeZone = timeZone
        for photo in registry.photos {
            reserve(photo.area, photo.folder, photo.stem)
            for place in photo.files.values { take(place.area, place.path) }
        }
        for (area, path) in known { take(area, PhotoRegistry.Place(area: area, path: path).whenShown.path) }
    }

    // MARK: Items

    /// Folder and stem for all files of a new item. `isOwn` tells whether something in the backup that the registry does
    /// not know is this very item, which happens after a catalog was lost. `album` is the folder of its shared album.
    mutating func place(
        for item: PhotoItem, inShared album: String? = nil, isOwn: (RelativePath) -> Bool = { _ in false }
    ) -> (area: PhotoArea, folder: String, stem: String) {
        let area = album == nil ? PhotoArea.photos : .shared, folder = album ?? folder(for: item), stem = Self.stem(of: item)
        let code = Self.code(for: item.id)
        for length in [0, 6, 12, code.count] {
            let name = length == 0 ? stem : stem + "_" + code.prefix(length)
            let main = Self.main(of: item).flatMap { try? RelativePath("\(folder)/\(name).\(Self.fileExtension(of: $0))") }
            if isFree(area, folder, name) || main.map(isOwn) == true {
                reserve(area, folder, name)
                return (area, folder, name)
            }
        }
        // Would take two items with the same identifier.
        let name = stem + "_" + UUID().uuidString
        reserve(area, folder, name)
        return (area, folder, name)
    }

    /// A name for the folder of an album that no other one has. `isFree` also takes it, so it is asked only until it agrees.
    static func folder(for album: PhotoAlbum, isFree: (String) -> Bool) -> String {
        let name = clean(album.name, orElse: "Album"), code = code(for: album.id)
        let names = [name] + [6, 12, code.count].map { name + "_" + code.prefix($0) }
        return names.first(where: isFree) ?? name + "_" + UUID().uuidString
    }

    private static let edited = "_edited"

    private func isFree(_ area: PhotoArea, _ folder: String, _ stem: String) -> Bool {
        ["", Self.edited].allSatisfy { !taken.contains(Self.key(area, "\(folder)/\(stem)\($0)")) }
    }

    private mutating func reserve(_ area: PhotoArea, _ folder: String, _ stem: String) {
        for end in ["", Self.edited] { taken.insert(Self.key(area, "\(folder)/\(stem)\(end)")) }
    }

    private mutating func take(_ area: PhotoArea, _ path: RelativePath) {
        let name = path.name, dot = name.lastIndex(of: UInt8(ascii: ".")).map { name.distance(from: $0, to: name.endIndex) } ?? 0
        taken.insert(Self.key(area, String(decoding: path.bytes.dropLast(dot), as: UTF8.self)))
    }

    private static func key(_ area: PhotoArea, _ path: String) -> [UInt8] { SearchText.fold(Array("\(area.rawValue)/\(path)".utf8)) }

    /// In the time of the place where it was taken, or else of this Mac.
    private func folder(for item: PhotoItem) -> String {
        guard let date = item.created else { return "Without Date" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = item.secondsFromGMT.flatMap(TimeZone.init(secondsFromGMT:)) ?? timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let year = String(format: "%04d", parts.year!), month = year + String(format: "-%02d", parts.month!)
        return switch folders {
        case .year: year
        case .month: "\(year)/\(month)"
        case .day: "\(year)/\(month)/\(month)" + String(format: "-%02d", parts.day!)
        }
    }

    // MARK: Files

    /// The files of an item with the keys that find them again.
    static func keys(of item: PhotoItem) -> [(key: PhotoRegistry.Key, file: PhotoFile)] {
        var counts: [String: Int] = [:]
        return item.files.map { file in
            let end = fileExtension(of: file).lowercased(), kind = "\(file.role.rawValue).\(end)"
            defer { counts[kind, default: 0] += 1 }
            return (.init(role: file.role, fileExtension: end, position: counts[kind] ?? 0), file)
        }
    }

    /// A path for a file of an item that has none yet.
    mutating func place(for file: PhotoFile, of photo: PhotoRegistry.Photo) -> PhotoRegistry.Place {
        let role = file.role, end = Self.fileExtension(of: file)
        let isPhoto = role.isOriginal || role.isEdited || role == .editSteps
        let area = isPhoto ? photo.area : .library
        let folder = isPhoto ? photo.folder : (photo.area == .shared ? "Other/\(PhotoArea.shared.name)/" : "Other/") + photo.folder
        let stem = photo.stem + (role.isEdited ? Self.edited : isPhoto ? "" : "_\(role.rawValue)")
        let own = Set(photo.files.values.map { SearchText.fold($0.fullPath.bytes) })
        // The stem belongs to the item, so only its own files can be in the way. A number makes it another stem.
        for number in 1... {
            let name = "\(folder)/\(stem)" + (number == 1 ? "" : "_\(number)")
            let place = try! PhotoRegistry.Place(area: area, path: RelativePath(name + "." + end))
            if own.contains(SearchText.fold(place.fullPath.bytes)) { continue }
            if number > 1, taken.contains(Self.key(area, name)) { continue }
            take(area, place.path)
            return place
        }
        fatalError("There are always more numbers")
    }

    // MARK: Parts of names

    private static func main(of item: PhotoItem) -> PhotoFile? {
        [PhotoRole.photo, .video, .audio].lazy.compactMap { role in item.files.first { $0.role == role } }.first
            ?? item.files.first { $0.role.isOriginal } ?? item.files.first
    }

    private static func stem(of item: PhotoItem) -> String {
        guard let name = main(of: item)?.name else { return "Photo" }
        return clean(name.lastIndex(of: ".").map { String(name[..<$0]) } ?? name)
    }

    /// Something that every volume can store, and that looks as much like the name as possible.
    static func clean(_ name: String, orElse fallback: String = "Photo") -> String {
        var result = "", bytes = 0
        for character in name.precomposedStringWithCanonicalMapping {
            let isAllowed = character.unicodeScalars.allSatisfy {
                !forbidden.contains($0) && $0.properties.generalCategory != .control && !(0xE000...0xF8FF).contains($0.value)
            }
            let next = isAllowed ? String(character) : "_"
            bytes += next.utf8.count
            // Leaves room for everything that comes behind it.
            if bytes > 180 { break }
            result += next
        }
        // Some servers drop dots and spaces at the end.
        result = String(result.drop { $0 == " " })
        while let last = result.last, last == "." || last == " " { result.removeLast() }
        if result.first == "." { result = "_" + result.dropFirst() }
        if result.isEmpty { return fallback }
        return DestinationStore.isReserved(Array(result.utf8)[...]) ? "_" + result : result
    }

    private static let forbidden = Set("/\\:*?\"<>|".unicodeScalars)

    private static func fileExtension(of file: PhotoFile) -> String {
        if file.role == .editSteps { return "AAE" }
        guard let dot = file.name.lastIndex(of: ".") else { return "bin" }
        let end = file.name[file.name.index(after: dot)...]
        let isPlain = !end.isEmpty && end.utf8.count <= 10 && end.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return isPlain ? String(end) : "bin"
    }

    /// Letters and digits that nobody mixes up.
    static func code(for id: String) -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        return String(SHA256.hash(data: Data(id.utf8)).map { alphabet[Int($0) & 31] })
    }
}
