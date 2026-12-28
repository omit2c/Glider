import Foundation
import GliderEngine
import Observation

/// Walks through the states of one backup. Reads only the catalog on this Mac, so it also works while the
/// destination is away.
@MainActor @Observable public final class StateBrowser {
    /// Where in a state the user is. Without a path it is the source itself.
    public struct Place: Hashable, Sendable {
        public var source: Catalog.Source
        public var path: RelativePath?

        public init(source: Catalog.Source, path: RelativePath?) {
            self.source = source
            self.path = path
        }
    }

    public struct Item: Identifiable, Hashable, Sendable {
        public var entry: Catalog.Entry
        public var source: Catalog.Source
        /// The run had to leave this file out, so an older version stands for it.
        public var isSubstitute = false
        /// Recorded, but its contents are not kept any more.
        public var isGone: Bool { entry.location == .removed && entry.version.kind != .folder }
        public var isFolder: Bool { entry.version.kind == .folder }

        public var id: Catalog.Entry.ID { entry.id }
        public var name: String { String(decoding: entry.path.bytes.split(separator: UInt8(ascii: "/")).last ?? [], as: UTF8.self) }
        public var fullPath: String { "\(source.folderName)/\(entry.path)" }
    }

    /// Newest first.
    public private(set) var states: [Catalog.Run] = []
    public private(set) var sources: [Catalog.Source] = []
    public private(set) var run: Catalog.Run?
    public private(set) var place: Place?
    public private(set) var items: [Item] = []
    /// Items the shown state should have and does not.
    public private(set) var missing: [OmittedItem] = []
    public private(set) var results: [Item]?
    public private(set) var versions: [Catalog.PathVersion] = []
    public private(set) var failure: (any Error)?

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var preset: Preset
    @ObservationIgnored private var omissions: [Catalog.Omission] = []
    /// Only the newest request may change what is shown.
    @ObservationIgnored private var request = 0
    @ObservationIgnored private var searchRequest = 0

    public init(_ model: PresetModel, in app: AppModel) {
        self.app = app
        preset = model.preset
    }

    /// Keeps the chosen state and folder if they are still there.
    public func load(_ model: PresetModel) async {
        preset = model.preset
        guard preset.backupSetID != nil else { return }
        await attempt { [self] in
            let catalog = try app.catalog(of: preset)
            states = try await catalog.offeredRuns()
            sources = try await catalog.sources()
        }
        await show(states.first { $0.id == run?.id } ?? states.first)
    }

    public func show(_ run: Catalog.Run?) async {
        self.run = run
        guard let run else {
            (items, place, missing, omissions) = ([], nil, [], [])
            return
        }
        await attempt { [self] in
            omissions = try await app.catalog(of: preset).omissions(in: run.id)
            let names = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.folderName) })
            missing = omissions.compactMap { OmittedItem($0, sources: names) }
        }
        if place == nil, sources.count == 1 { place = Place(source: sources[0], path: nil) }
        await open(place)
    }

    /// Without a place, the user sees the list of sources. If the folder does not exist in this state, the
    /// next one above it opens.
    public func open(_ place: Place?) async {
        request += 1
        let request = request
        var place = place
        while let wanted = place, let path = wanted.path, let run {
            let exists = (try? await contains(path, wanted.source, run)) ?? true
            if exists { break }
            place = Place(source: wanted.source, path: path.parentFolder)
        }
        guard request == self.request else { return }
        self.place = place
        guard let place, let run else {
            items = []
            return
        }
        await attempt { [self] in
            let entries = try await app.catalog(of: preset).folder(place.path, of: run.id, source: place.source.id)
            guard request == self.request else { return }
            let substitutes = Set(omissions.compactMap(\.fallback))
            items = entries.map { Item(entry: $0, source: place.source, isSubstitute: substitutes.contains($0.id)) }.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    private func contains(_ path: RelativePath, _ source: Catalog.Source, _ run: Catalog.Run) async throws -> Bool {
        try await app.catalog(of: preset).folder(path.parentFolder, of: run.id, source: source.id).contains {
            $0.path == path && $0.version.kind == .folder
        }
    }

    public func open(_ item: Item) async {
        guard item.isFolder else { return }
        await open(Place(source: item.source, path: item.entry.path))
    }

    public func goUp() async {
        guard let place else { return }
        if let path = place.path {
            await open(Place(source: place.source, path: path.parentFolder))
        } else if sources.count > 1 {
            await open(nil as Place?)
        }
    }

    public var canGoUp: Bool { place.map { $0.path != nil || sources.count > 1 } ?? false }

    /// The folders from the source down to the shown one.
    public var trail: [(name: String, place: Place)] {
        guard let place else { return [] }
        var trail = [(place.source.folderName, Place(source: place.source, path: nil))]
        let parts = place.path?.bytes.split(separator: UInt8(ascii: "/")) ?? []
        for count in parts.indices {
            let path = try? RelativePath(validating: Array(parts[...count].joined(separator: [UInt8(ascii: "/")])))
            trail.append((String(decoding: parts[count], as: UTF8.self), Place(source: place.source, path: path)))
        }
        return trail
    }

    // MARK: Search and versions

    /// Finds names and paths in all states, also deleted ones. An empty text ends the search.
    public func search(_ text: String) async {
        searchRequest += 1
        let request = searchRequest
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            results = nil
            return
        }
        await attempt { [self] in
            let found = try await app.catalog(of: preset).search(text)
            guard request == searchRequest else { return }
            let names = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
            results = found.compactMap { entry in names[entry.sourceID].map { Item(entry: entry, source: $0) } }
        }
    }

    public func loadVersions(of item: Item?) async {
        versions = []
        guard let item, !item.isFolder else { return }
        await attempt { [self] in versions = try await app.catalog(of: preset).versions(of: item.entry.path, source: item.source.id) }
    }

    private func attempt(_ work: () async throws -> Void) async {
        do {
            try await work()
            failure = nil
        } catch { failure = error }
    }
}

extension RelativePath {
    var parentFolder: RelativePath? {
        guard let slash = bytes.lastIndex(of: UInt8(ascii: "/")) else { return nil }
        return try? RelativePath(validating: Array(bytes[..<slash]))
    }
}
