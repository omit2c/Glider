import Foundation

/// A folder that Finder shows in iCloud Drive although it lies elsewhere: iCloud Drive itself, or the
/// folder of an app.
public struct CloudFolder: Hashable, Sendable, Identifiable {
    /// The name of the container, for example `iCloud~org~example~Notes`. It never changes.
    public let id: String
    public let url: URL
    public let displayName: String
    /// Why macOS refuses to open the folder. The user has to know before the first run.
    public let problem: Int32?

    public var isDrive: Bool { id == Self.drive }

    private static let drive = "com~apple~CloudDocs"

    /// `~/Library/Mobile Documents` of this user.
    public static var container: URL { Sandbox.home.appending(path: "Library/Mobile Documents", directoryHint: .isDirectory) }
    /// iCloud Drive itself.
    public static var driveURL: URL { container.appending(path: drive, directoryHint: .isDirectory) }

    /// Lists iCloud Drive first and then the app folders by name.
    ///
    /// The hidden flag tells the containers that Finder does not show, see `docs/decisions/0003-access.md`.
    /// It may go away once an app stores its first file, so this has to be asked again before every run.
    /// Reads no files, but blocks like every file call. Throws if there is no iCloud or no permission.
    public static func visible(in container: URL = container) throws -> [CloudFolder] {
        let folder = open(container.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        close(folder)
        return try FileManager.default.contentsOfDirectory(atPath: container.path).compactMap { CloudFolder($0, in: container) }
            .sorted { ($0.isDrive ? 0 : 1, $0.displayName.lowercased(), $0.id) < ($1.isDrive ? 0 : 1, $1.displayName.lowercased(), $1.id) }
    }

    /// The folder that Finder shows in iCloud Drive for this one, if it is one.
    init?(at folder: URL, in container: URL = container) {
        let parts = folder.resolvingSymlinksInPath().pathComponents, start = container.resolvingSymlinksInPath().pathComponents
        guard parts.count > start.count, parts.starts(with: start) else { return nil }
        self.init(parts[start.count], in: container)
        guard url.resolvingSymlinksInPath().pathComponents == parts else { return nil }
    }

    /// Returns nothing for what Finder does not show either.
    private init?(_ name: String, in container: URL) {
        let folder = container.appending(path: name, directoryHint: .isDirectory)
        var info = stat()
        guard !name.hasPrefix("."), lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_flags & UInt32(UF_HIDDEN) == 0
        else { return nil }
        id = name
        // An app shares only this part of its container.
        url = name == Self.drive ? folder : folder.appending(path: "Documents", directoryHint: .isDirectory)
        let opened = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        problem = opened >= 0 ? nil : errno
        if opened >= 0 { close(opened) }
        // An app that has stored nothing yet.
        if problem == ENOENT { return nil }
        if name == Self.drive {
            displayName = "iCloud Drive"
        } else {
            let values = try? folder.resourceValues(forKeys: [.ubiquitousItemContainerDisplayNameKey])
            displayName = values?.ubiquitousItemContainerDisplayName ?? String(name.split(separator: "~").last ?? name[...])
        }
    }
}

extension Preset {
    /// Adds the folders that are no source yet, for example for "All of iCloud Drive". Folders that are gone
    /// or hidden by now stay, because a missing source is no deletion.
    ///
    /// A source keeps the name it gets here, also when the app is renamed later.
    public mutating func addSources(for folders: [CloudFolder]) throws {
        for folder in folders where folder.problem == nil {
            let name = try RelativePath("folder")
            let isKnown = sources.contains { source in
                let places = [folder.url, source.folder?.locate()].compactMap(\.self).map { ScanSource(name: name, url: $0.resolvingSymlinksInPath()) }
                return !SourceOverlap.find(in: places).isEmpty
            }
            if isKnown { continue }
            try sources.append(.init(folderName: freeFolderName(folder.displayName, or: folder.id), folder: FolderReference(to: folder.url)))
        }
    }

    /// Adds a folder that the user has chosen, under its own name. Can block.
    public mutating func addSource(_ folder: URL) throws {
        // The folder of an app is called "Documents", which says nothing.
        let shown = CloudFolder(at: folder)?.displayName ?? FileManager.default.displayName(atPath: folder.path)
        try sources.append(.init(folderName: freeFolderName(shown, or: folder.lastPathComponent), folder: FolderReference(to: folder)))
    }

    private func freeFolderName(_ shown: String, or fallback: String) -> String {
        let shown = shown.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let name = Self.isSafe(folderName: shown) ? shown : Self.isSafe(folderName: fallback) ? fallback : "Source"
        let taken = Set(sources.map { SearchText.fold(Array($0.folderName.utf8)) })
        return sequence(first: 1) { $0 + 1 }.lazy.map { $0 == 1 ? name : "\(name) \($0)" }
            .first { !taken.contains(SearchText.fold(Array($0.utf8))) }!
    }
}
