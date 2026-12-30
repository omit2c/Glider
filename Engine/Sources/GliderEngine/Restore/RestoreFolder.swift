import Foundation

/// The folder that gets the restored files. Every call starts from the open folder and refuses links on the
/// way, so nothing can end up outside, whatever the backup or the folder contains.
///
/// Files are built up in a temporary folder of the system on the same volume. So a backup or a sync service
/// that watches the folder never sees half a file.
///
/// In the sandbox, macOS marks whatever is written there like a download, and restored apps and scripts would not
/// open. It does not do that in folders that the user has chosen, so there the temporary folder is a hidden one
/// inside. iCloud Drive leaves it out because of its extension.
final class RestoreFolder: Sendable {
    let url: URL
    let folder: OpenFolder
    let temporary: OpenFolder
    private let temporaryURL: URL

    init(_ url: URL, staysInside: Bool = Sandbox.isActive) throws {
        self.url = url
        folder = try Self.open(url)
        if staysInside {
            temporaryURL = url.appending(path: ".Glider-\(UUID().uuidString).nosync", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: temporaryURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } else {
            temporaryURL = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        }
        temporary = try Self.open(temporaryURL)
    }

    deinit { try? FileManager.default.removeItem(at: temporaryURL) }

    private static func open(_ url: URL) throws -> OpenFolder {
        let descriptor = Darwin.open(url.path.inSystemForm, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return try OpenFolder(descriptor: descriptor)
    }

    func url(of path: RelativePath) -> URL { url.appending(path: path.description) }

    /// Returns nothing if the place is free.
    func facts(at path: RelativePath) throws -> (kind: FileKind?, facts: FileFacts)? {
        guard let info = try folder.status(of: path) else { return nil }
        let kind = FoundItem(info).kind
        return (kind, FileFacts(info, kind: kind ?? .file))
    }

    /// Moves a finished item to a free place.
    func publish(_ name: RelativePath, at path: RelativePath) throws {
        if rename(name, path, UInt32(RENAME_EXCL)) { return }
        if errno == ENOTSUP {
            guard try facts(at: path) == nil else { throw RestoreProblem.placeTaken }
            if rename(name, path, 0) { return }
        }
        throw Self.problem(errno)
    }

    /// Replaces what is there, if it is still what the user has seen. The old item ends up in the temporary
    /// folder, under the returned name.
    func replace(_ existing: FileFacts, at path: RelativePath, with name: RelativePath) throws -> RelativePath {
        guard let found = try facts(at: path)?.facts, found.isUnchanged(since: existing) else { throw RestoreProblem.changedMeanwhile }
        if rename(name, path, UInt32(RENAME_SWAP)) { return name }
        guard errno == ENOTSUP || errno == EINVAL else { throw Self.problem(errno) }
        let aside = try RelativePath(name.description + "-old")
        guard renameatx_np(folder.descriptor, folder.cString(path), temporary.descriptor, temporary.cString(aside), UInt32(RENAME_NOFOLLOW_ANY)) == 0 else {
            throw Self.problem(errno)
        }
        do { try publish(name, at: path) } catch {
            try? publish(aside, at: path)
            throw error
        }
        return aside
    }

    private func rename(_ name: RelativePath, _ path: RelativePath, _ options: UInt32) -> Bool {
        renameatx_np(
            temporary.descriptor, temporary.cString(name), folder.descriptor, folder.cString(path), options | UInt32(RENAME_NOFOLLOW_ANY)) == 0
    }

    /// Publishes under the first free name such as `Quote (restored 2).pdf`.
    func publishNextTo(
        _ path: RelativePath, label: String = "restored", _ publish: (RelativePath) throws -> Void
    ) throws -> RelativePath {
        for number in 1..<1_000 {
            let name = try Self.name(path, label, number)
            do {
                try publish(name)
                return name
            } catch RestoreProblem.placeTaken {}
        }
        throw RestoreProblem.placeTaken
    }

    static func name(_ path: RelativePath, _ label: String, _ number: Int) throws -> RelativePath {
        let name = path.name
        let dot = name.lastIndex(of: UInt8(ascii: ".")).flatMap { $0 > name.startIndex ? $0 : nil } ?? name.endIndex
        let suffix = Array((number == 1 ? " (\(label))" : " (\(label) \(number))").utf8) + name[dot...]
        var end = min(dot, name.startIndex + max(0, 255 - suffix.count))
        // A name has at most 255 bytes, and no character may be cut in half.
        while end < dot, end > name.startIndex, name[end] & 0xC0 == 0x80 { end -= 1 }
        let new = Array(name[..<end]) + suffix
        return try path.parent.map { try $0.appending(new) } ?? RelativePath(validating: new)
    }

    func makeFolder(_ path: RelativePath, _ mode: mode_t) throws {
        // mkdirat would follow a link on the way, so it starts from the opened parent.
        let parent = try path.parent.map { path in try Self.writing { try folder.folder(path) } } ?? folder
        guard mkdirat(parent.descriptor, folder.cName(path), mode) == 0 else {
            throw Self.problem(errno)
        }
    }

    /// The files and links below a folder in the temporary folder, for one that was replaced.
    func contents(ofTemporary name: RelativePath) throws -> [RelativePath] {
        let folder = temporaryURL.appending(path: name.description)
        return try FileManager.default.subpathsOfDirectory(atPath: folder.path).compactMap { path in
            guard path.split(separator: "/").last != ".DS_Store" else { return nil }
            var info = stat()
            guard lstat(folder.appending(path: path).path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR else { return nil }
            return try RelativePath(path)
        }
    }

    /// Makes a folder in place of a file or link that the user has given up.
    func replaceWithFolder(_ existing: FileFacts, at path: RelativePath, _ mode: mode_t, aside name: RelativePath) throws {
        guard let found = try facts(at: path), found.kind != .folder, found.facts.isUnchanged(since: existing) else {
            throw RestoreProblem.changedMeanwhile
        }
        guard renameatx_np(folder.descriptor, folder.cString(path), temporary.descriptor, temporary.cString(name), UInt32(RENAME_NOFOLLOW_ANY)) == 0 else {
            throw Self.problem(errno)
        }
        do { try makeFolder(path, mode) } catch {
            try? publish(name, at: path)
            throw error
        }
    }

    // MARK: Errors

    static func problem(_ code: Int32) -> any Error {
        switch code {
        case EEXIST, ENOTEMPTY: RestoreProblem.placeTaken
        case ELOOP: RestoreProblem.linkInPath
        case ENOSPC, EDQUOT: DestinationError.full
        default: RestoreProblem.notWritten(errno: code)
        }
    }

    /// Turns errors that concern one item into a problem.
    static func writing<Value>(_ work: () throws -> Value) throws -> Value {
        do { return try work() } catch DestinationError.failed(_, let code) {
            throw problem(code)
        } catch POSIXError.EEXIST {
            throw RestoreProblem.placeTaken
        }
    }
}
