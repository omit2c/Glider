import Foundation

/// What Photos knows about its items and what no file contains, so that somebody can put all of it back together one day.
/// The guide describes the format.
struct PhotoLists {
    static let items = try! RelativePath("items.json")
    static let albums = try! RelativePath("albums.json")
    static let names: Set = [items, albums]
    private static let format = 1

    private struct Item: Codable {
        struct File: Codable {
            /// Below the folder with the current state.
            var path: String
            var type: String
            var size: Int64
            var sha256: String
        }

        /// Of the original.
        var name: String?
        var taken: Date?
        var secondsFromGMT: Int?
        var edited: Date?
        var latitude: Double?
        var longitude: Double?
        var isFavorite: Bool?
        var isHidden: Bool?
        var caption: String?
        var keywords: [String]?
        // Everything from here on belongs to the backup.
        var id: String?
        var cloudID: String?
        /// Set if the item is not in the library any more: "missing" if nobody has confirmed that it was deleted.
        var state: String?
        var files: [File]?
    }

    private struct Album: Encodable {
        var id: String
        var name: String
        var folders: [String]
        var items: [String]
        var isShared: Bool?
    }

    let registry: PhotoRegistry
    /// Empty if the user does not want them.
    let albums: [PhotoAlbum]?
    /// Everything that is in `Current`.
    let copies: [PhotoArea: [Catalog.Entry]]

    /// What stays known of an item after it has left the library.
    static func details(of item: PhotoItem) throws -> Data {
        try encoder.encode(Item(
            name: item.files.first { $0.role.isOriginal }?.name, taken: item.created, secondsFromGMT: item.secondsFromGMT, edited: item.adjusted,
            latitude: item.latitude, longitude: item.longitude, isFavorite: item.isFavorite ? true : nil, isHidden: item.isHidden ? true : nil,
            caption: item.caption, keywords: item.keywords.isEmpty ? nil : item.keywords))
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    func files() throws -> [(path: RelativePath, contents: Data)] {
        var versions: [RelativePath: Catalog.Version] = [:]
        for (area, entries) in copies { for entry in entries { versions[area.name.appending(entry.path)] = entry.version } }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let list = registry.photos.compactMap { photo -> Item? in
            let files = photo.files.compactMap { key, place -> Item.File? in
                guard let version = versions[place.fullPath], let sha256 = version.sha256 else { return nil }
                return Item.File(path: place.fullPath.description, type: key.role.name, size: version.size, sha256: sha256.hex)
            }.sorted { $0.path < $1.path }
            if photo.state != .present, files.isEmpty { return nil }
            // Better a line without details than no list at all.
            var item = (try? decoder.decode(Item.self, from: photo.details)) ?? Item()
            item.id = photo.id
            item.cloudID = photo.cloudID
            item.state = switch photo.state {
            case .present: nil
            case .missing: "missing"
            case .deleted: "deleted"
            }
            item.files = files
            return item
        }
        var result = try [(Self.items, Self.document("items", list))]
        if let albums {
            try result.append((Self.albums, Self.document("albums", albums.map {
                Album(id: $0.id, name: $0.name, folders: $0.folders, items: $0.items, isShared: $0.isShared ? true : nil)
            })))
        }
        return result
    }

    /// One line for each element, so that two versions can be compared with ordinary tools.
    private static func document(_ name: String, _ elements: [some Encodable]) throws -> Data {
        let encoder = encoder
        var data = Data("{\"format\":\(format),\"\(name)\":[\n".utf8)
        for (index, element) in elements.enumerated() {
            if index > 0 { data.append(Data(",\n".utf8)) }
            data.append(try encoder.encode(element))
        }
        data.append(Data("\n]}\n".utf8))
        return data
    }
}
