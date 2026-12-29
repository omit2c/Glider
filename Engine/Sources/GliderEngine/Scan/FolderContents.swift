import Foundation


/// What a backup would copy from one folder, for people who wonder what all these files are.
///
/// Comes from names and sizes only. Nothing is opened or downloaded.
public struct FolderContents: Sendable {
    public struct Size: Hashable, Sendable {
        public var files = 0
        public var bytes: Int64 = 0

        static func += (one: inout Self, other: Self) {
            one.files += other.files
            one.bytes += other.bytes
        }
    }

    /// What decides which folder comes first.
    public enum Order: Sendable {
        case files, bytes

        fileprivate func isBefore(_ one: Size, _ other: Size) -> Bool? {
            let (first, second) = self == .files ? (Int64(one.files), Int64(other.files)) : (one.bytes, other.bytes)
            return first == second ? nil : first > second
        }
    }

    public struct Folder: Sendable, Identifiable {
        public var path: RelativePath
        /// With everything below it.
        public var size: Size
        /// What most of it is, without the dot. Never more than three.
        public var fileExtensions: [String]
        /// False if an exception of the preset keeps it whatever the rules say.
        public var canBeExcluded: Bool
        /// Empty for a folder without folders.
        public var folders: [Folder]?

        public var id: RelativePath { path }
    }

    public enum Kind: Hashable, Sendable, CaseIterable {
        case buildOutput, otherCode, finishedApps, logs, caches
    }

    /// Folders with the same name that are probably not worth a backup.
    public struct Group: Sendable, Identifiable {
        public var kind: Kind
        /// Of all its folders, or `.app` and the like for everything with this ending.
        public var name: String
        public var size: Size
        public var folders: [Folder]
        /// Folders that only share the name. A rule for the name leaves them out as well.
        public var lookalikes: Int
        /// Leaves out these folders and later ones inside the folder that was read. Empty if no pattern can say that.
        public var ruleInside: Rule.Kind?
        /// The same for every folder of a preset.
        public var ruleEverywhere: Rule.Kind

        public var id: String { name }
    }

    public var folder: Folder
    /// Files that are in the folder itself and not in one below it.
    public var looseFiles: Size
    public var groups: [Group]
    /// Folders that are worth a recommendation now, maybe with the one that was read.
    public var suggestions: [FolderSuggestion]
    /// False if something could not be read.
    public var isComplete: Bool

    /// Returns nothing if the folder cannot be read at all or the task was canceled.
    public static func read(
        _ path: RelativePath, at url: URL, matcher: RuleMatcher, thresholds: SuggestionThresholds, order: Order
    ) async -> FolderContents? {
        let scanner = SourceScanner(
            sources: [ScanSource(name: path, url: url)], matcher: matcher, thresholds: thresholds, prepareThread: OffloadedItems.allowListing)
        var tree = FolderTree(root: path), suggestions: [FolderSuggestion] = [], isComplete: Bool?
        for await event in scanner.scan() {
            switch event {
            case .entry(let entry): tree.add(entry, canBeExcluded: entry.facts.kind == .folder && !matcher.alwaysIncludes(entry.path))
            case .suggestion(let suggestion): suggestions.append(suggestion)
            case .finished(let wasReadable): isComplete = wasReadable
            case .offloadedPackage, .unreadable, .skipped: break
            }
        }
        guard let isComplete, tree.hasRoot else { return nil }
        tree.addUp()
        return FolderContents(
            folder: tree.folder(0, order), looseFiles: tree.looseFiles, groups: tree.groups(order), suggestions: suggestions,
            isComplete: isComplete)
    }
}

/// The folders in the order of the scan, so parents always come before what is in them.
private struct FolderTree {
    struct Node {
        let path: RelativePath
        let canBeExcluded: Bool
        var size = FolderContents.Size()
        var types: [[UInt8]: FolderContents.Size] = [:]
        var folders: [Int] = []
        var hasLicense = false
    }

    private let root: RelativePath
    private var nodes: [Node] = []
    private var positions: [RelativePath: Int] = [:]
    private(set) var looseFiles = FolderContents.Size()

    init(root: RelativePath) { self.root = root }

    var hasRoot: Bool { !nodes.isEmpty }

    mutating func add(_ entry: ScannedEntry, canBeExcluded: Bool) {
        let parent = entry.path == root ? nil : entry.path.parent.flatMap { positions[$0] }
        if entry.facts.kind == .folder {
            positions[entry.path] = nodes.count
            if let parent { nodes[parent].folders.append(nodes.count) }
            nodes.append(Node(path: entry.path, canBeExcluded: canBeExcluded))
        } else if let parent {
            let size = FolderContents.Size(files: 1, bytes: entry.facts.size), name = Array(entry.path.name)
            nodes[parent].size += size
            nodes[parent].types[FileCategory.fileExtension(of: name), default: .init()] += size
            if !nodes[parent].hasLicense { nodes[parent].hasLicense = Names.isLicense(name) }
        }
    }

    mutating func addUp() {
        looseFiles = nodes[0].size
        for index in nodes.indices.reversed() {
            for folder in nodes[index].folders {
                nodes[index].size += nodes[folder].size
                nodes[index].types.merge(nodes[folder].types) { one, other in
                    var sum = one
                    sum += other
                    return sum
                }
            }
        }
    }

    func folder(_ index: Int, _ order: FolderContents.Order, withFolders: Bool = true) -> FolderContents.Folder {
        let node = nodes[index]
        // An empty folder says nothing about files.
        let folders = (withFolders ? node.folders : []).filter { nodes[$0].size.files > 0 }.map { folder($0, order) }
            .sorted { order.isBefore($0.size, $1.size) ?? ($0.path < $1.path) }
        let types = node.types.filter { !$0.key.isEmpty }
            .sorted { order.isBefore($0.value, $1.value) ?? $0.key.lexicographicallyPrecedes($1.key) }
        return FolderContents.Folder(
            path: node.path, size: node.size, fileExtensions: types.prefix(3).map { String(decoding: $0.key, as: UTF8.self) },
            canBeExcluded: node.canBeExcluded, folders: folders.isEmpty ? nil : folders)
    }

    // MARK: Groups

    private static let minimum = FolderContents.Size(files: 50, bytes: 10_000_000)

    /// The outermost match counts, so no file is in two groups.
    func groups(_ order: FolderContents.Order) -> [FolderContents.Group] {
        var found: [String: [(index: Int, kind: FolderContents.Kind)]] = [:], others: [String: Int] = [:]
        var open = nodes[0].folders
        while let index = open.popLast() {
            guard nodes[index].size.files > 0, let name = String(validating: nodes[index].path.name, as: UTF8.self) else { continue }
            if nodes[index].canBeExcluded, let kind = kind(of: index, name: name) {
                found[Names.bundle(name)?.ending ?? name, default: []].append((index, kind))
            } else {
                others[name, default: 0] += 1
                open += nodes[index].folders
            }
        }
        return found.compactMap { name, matches -> FolderContents.Group? in
            let size = matches.reduce(into: FolderContents.Size()) { $0 += nodes[$1.index].size }
            guard size.files >= Self.minimum.files || size.bytes >= Self.minimum.bytes else { return nil }
            let main = matches.max { nodes[$0.index].size.files < nodes[$1.index].size.files }!
            let isBundle = Names.bundle(name) != nil
            return FolderContents.Group(
                kind: main.kind, name: name, size: size,
                folders: matches.map { folder($0.index, order, withFolders: false) }.sorted { order.isBefore($0.size, $1.size) ?? ($0.path < $1.path) },
                lookalikes: others[name] ?? 0, ruleInside: ruleInside(name, isEnding: isBundle),
                ruleEverywhere: isBundle ? .fileExtension(String(name.dropFirst())) : .folderName(name))
        }
        .sorted { order.isBefore($0.size, $1.size) ?? ($0.name < $1.name) }
    }

    /// Patterns have no way to say that a star is only a star.
    private func ruleInside(_ name: String, isEnding: Bool) -> Rule.Kind? {
        guard let folder = String(validating: root.bytes, as: UTF8.self), !(folder + name).contains(where: { "*?".contains($0) })
        else { return nil }
        return .pattern("\(folder)/**/\(isEnding ? "*" : "")\(name)")
    }

    private func kind(of index: Int, name: String) -> FolderContents.Kind? {
        if let bundle = Names.bundle(name) { return bundle.kind }
        let node = nodes[index], name = name.lowercased()
        if Names.packages.contains(name) { return .otherCode }
        if Names.caches.contains(name) { return .caches }
        if Names.build.contains(name) { return .buildOutput }
        if Names.maybeBuild.contains(name), node.types.keys.contains(where: Names.buildTypes.contains) { return .buildOutput }
        if Names.logs.contains(name), 2 * (node.types[Array("log".utf8)]?.files ?? 0) >= node.size.files { return .logs }
        // Whoever collects code from others keeps their licenses.
        return node.folders.count { nodes[$0].hasLicense } >= 3 ? .otherCode : nil
    }
}

/// All in lower case.
private enum Names {
    static let packages: Set = [
        "node_modules", "bower_components", "vendor", "pods", "carthage", "site-packages", ".venv", "venv", ".tox",
    ]
    static let caches: Set = ["cache", "caches", ".cache", "__pycache__", ".pytest_cache", ".mypy_cache"]
    /// Whatever else the profiles know is made by a build.
    static let build = Set(SuggestionThresholds.buildFolderNames.map { $0.lowercased() }).subtracting(packages).subtracting(caches)
    /// Common names for other things, too, so there has to be something from a build in them.
    static let maybeBuild: Set = ["debug", "release", "x64", "x86", "arm64", "bin", "obj", "out"]
    static let buildTypes = Set([
        "o", "obj", "pdb", "ilk", "idb", "tlog", "class", "pch", "pcm", "dia", "swiftmodule",
    ].map { Array($0.utf8) })
    static let logs: Set = ["log", "logs"]

    private static let bundles: [String: FolderContents.Kind] = [
        ".app": .finishedApps, ".xcarchive": .finishedApps, ".framework": .otherCode, ".xcframework": .otherCode,
    ]

    /// Folders that belong together because of how their names end.
    static func bundle(_ name: String) -> (ending: String, kind: FolderContents.Kind)? {
        guard let dot = name.lastIndex(of: ".") else { return nil }
        let ending = name[dot...].lowercased()
        return bundles[ending].map { (ending, $0) }
    }

    static func isLicense(_ name: [UInt8]) -> Bool {
        let start = String(decoding: name.prefix(7), as: UTF8.self).lowercased()
        return ["license", "licence", "copying"].contains(start)
    }
}
