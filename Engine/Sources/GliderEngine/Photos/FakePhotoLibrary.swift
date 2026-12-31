#if DEBUG
import Foundation
import Synchronization

/// Plays the Photos library, so that no test needs the real one. Everything is in one file, where another process
/// finds it, too.
package final class FakePhotoLibrary: PhotoLibrary {
    package struct Item: Codable, Sendable {
        package struct File: Codable, Sendable {
            package var role: PhotoRole
            package var name: String
            package var contents: Data
            package var isLocal = true
            /// What Photos says about the size, if that is wrong.
            package var announced: Int64?
            package var isSizeKnown = true

            package init(_ role: PhotoRole, _ name: String, _ text: String, isLocal: Bool = true) {
                self.role = role
                self.name = name
                contents = Data(text.utf8)
                self.isLocal = isLocal
            }
        }

        package var cloudID: String?
        package var created: Date?
        package var secondsFromGMT: Int?
        package var adjusted: Date?
        package var isFavorite = false
        package var isHidden = false
        package var isScreenshot = false
        package var isUnselectedBurstPhoto = false
        package var duration: Double?
        package var caption: String?
        package var keywords: [String]?
        package var latitude: Double?
        package var longitude: Double?
        /// The identifier of a shared album. The item is not in the own library then.
        package var sharedAlbum: String?
        package var files: [File]

        package init(_ files: [File], created: Date?) {
            self.files = files
            self.created = created
        }
    }

    package struct Album: Codable, Sendable {
        package var name: String
        package var folders: [String]
        package var items: [String]

        package init(_ name: String, in folders: [String] = [], items: [String]) {
            self.name = name
            self.folders = folders
            self.items = items
        }
    }

    private struct Token: Codable { let library: UUID, position: Int }

    package struct State: Codable, Sendable {
        /// Another number is another library, as far as its changes are concerned.
        package var library = UUID()
        package var items: [String: Item] = [:]
        package var albums: [Album] = []
        /// Names of shared albums by their identifiers.
        package var sharedAlbums: [String: String] = [:]
        package var deleted: [String] = []
        package var isAccessible = true
        /// Every look at the items fails.
        package var isBroken = false
        /// Photos has trouble with the contents of these items.
        package var brokenItems: Set<String> = []
        /// iCloud never delivers these items.
        package var silentItems: Set<String> = []
        /// Like the real one, which says that everything is here until somebody reads it.
        package var tellsWhatIsLocal = true
        /// iCloud answers with an error for these items.
        package var refusedItems: Set<String> = []
    }

    private let file: URL
    private let state: Mutex<State>
    private let reads = Mutex<[String]>([])
    /// Called before each piece that is read, with the name of the file.
    package let reading = Mutex<@Sendable (String) throws -> Void>({ _ in })
    /// Called with the size of everything that was downloaded. Like Photos, this keeps it.
    package let downloaded = Mutex<@Sendable (Int64) -> Void>({ _ in })

    package init(file: URL) throws {
        self.file = file
        let known = try? Data(contentsOf: file)
        state = try Mutex(known.map { try JSONDecoder().decode(State.self, from: $0) } ?? State())
    }

    package func change(_ body: (inout State) -> Void) throws {
        try state.withLock {
            body(&$0)
            try JSONEncoder().encode($0).write(to: file, options: .atomic)
        }
    }

    package subscript(id: String) -> Item? { state.withLock { $0.items[id] } }

    /// Like the user who empties "Recently Deleted".
    package func delete(_ ids: String...) throws {
        try change { state in
            for id in ids where state.items.removeValue(forKey: id) != nil { state.deleted.append(id) }
        }
    }

    /// The names of the files whose contents were asked for.
    package func takeReads() -> [String] { reads.withLock { reads in defer { reads = [] }; return reads.sorted() } }

    // MARK: PhotoLibrary

    package func requireAccess() throws {
        guard state.withLock(\.isAccessible) else { throw PhotoError.noAccess }
    }

    package func changeToken() throws -> Data {
        try state.withLock { try JSONEncoder().encode(Token(library: $0.library, position: $0.deleted.count)) }
    }

    package func deletedItems(since token: Data) throws -> Set<String>? {
        let token = try JSONDecoder().decode(Token.self, from: token)
        return state.withLock { $0.library == token.library ? Set($0.deleted.dropFirst(token.position)) : nil }
    }

    package func items(_ body: (PhotoItem) throws -> Void) throws {
        let state = state.withLock { $0 }
        for (id, item) in state.items.sorted(by: { $0.key < $1.key }) where item.sharedAlbum == nil { try body(Self.item(id, item)) }
        if state.isBroken { throw PhotoError.failed("broken") }
    }

    package func item(_ id: String) throws -> PhotoItem? { self[id].map { Self.item(id, $0) } }

    package func cloudIdentifiers(of ids: [String]) throws -> [String: String] {
        state.withLock { state in
            Dictionary(uniqueKeysWithValues: ids.compactMap { id in state.items[id]?.cloudID.map { (id, $0) } })
        }
    }

    package func albums() throws -> [PhotoAlbum] {
        state.withLock(\.albums).enumerated().map { PhotoAlbum(id: "album \($0)", name: $1.name, folders: $1.folders, items: $1.items) }
    }

    package func sharedAlbums(_ body: (PhotoItem) throws -> Void) throws -> [PhotoAlbum] {
        let state = state.withLock { $0 }
        return try state.sharedAlbums.sorted { $0.key < $1.key }.map { album, name in
            let items = state.items.filter { $0.value.sharedAlbum == album }.sorted { $0.key < $1.key }
            for (id, item) in items { try body(Self.item(id, item)) }
            return PhotoAlbum(id: album, name: name, items: items.map(\.key), isShared: true)
        }
    }

    package func isLocal(_ file: PhotoFile, of item: String) throws -> Bool {
        try find(file, of: item).isLocal || !state.withLock(\.tellsWhatIsLocal)
    }

    package func read(
        _ file: PhotoFile, of item: String, downloading: Bool, waiting: (Duration) throws -> Void, _ body: (Data) throws -> Void
    ) throws {
        let found = try find(file, of: item)
        guard found.isLocal || downloading else { throw PhotoError.onlyInICloud }
        reads.withLock { $0.append(file.name) }
        var silence = Duration.zero
        while !found.isLocal, state.withLock({ $0.silentItems.contains(item) }) {
            usleep(1_000)
            silence += .seconds(1)
            try waiting(silence)
        }
        if !found.isLocal, state.withLock({ $0.refusedItems.contains(item) }) { throw PhotoError.failed("refused") }
        for start in stride(from: 0, to: found.contents.count, by: 4) {
            try reading.withLock(\.self)(file.name)
            try body(found.contents[start..<min(start + 4, found.contents.count)])
        }
        guard !found.isLocal else { return }
        try change { state in
            guard let index = state.items[item]?.files.firstIndex(where: { $0.role == file.role && $0.name == file.name }) else { return }
            state.items[item]!.files[index].isLocal = true
        }
        downloaded.withLock(\.self)(Int64(found.contents.count))
    }

    private func find(_ file: PhotoFile, of item: String) throws -> Item.File {
        if state.withLock({ $0.brokenItems.contains(item) }) { throw PhotoError.failed("broken item") }
        guard let found = self[item]?.files.first(where: { $0.role == file.role && $0.name == file.name }) else { throw PhotoError.missing }
        return found
    }

    private static func item(_ id: String, _ item: Item) -> PhotoItem {
        var result = PhotoItem(id: id, created: item.created, files: item.files.map {
            PhotoFile(role: $0.role, name: $0.name, size: $0.isSizeKnown ? $0.announced ?? Int64($0.contents.count) : nil)
        })
        result.secondsFromGMT = item.secondsFromGMT
        result.adjusted = item.adjusted
        result.isFavorite = item.isFavorite
        result.isHidden = item.isHidden
        result.isScreenshot = item.isScreenshot
        result.isUnselectedBurstPhoto = item.isUnselectedBurstPhoto
        result.duration = item.duration
        result.caption = item.caption
        result.keywords = item.keywords ?? []
        (result.latitude, result.longitude) = (item.latitude, item.longitude)
        return result
    }
}
#endif
