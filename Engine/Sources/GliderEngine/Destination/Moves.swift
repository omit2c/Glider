import Foundation

extension DestinationStore {
    // MARK: Moves

    /// Carries out a move, creating the parent folders. Repeating a finished move changes nothing.
    ///
    /// Before a file in `Current`, `Versions` or `Deleted` is moved or replaced, its size and time are
    /// compared with the catalog. A new path costs only the rename.
    public func perform(_ move: Move) throws {
        try requireClaim()
        let from = try path(move.from), to = try path(move.to)
        do {
            if case .staging = move.from {} else if try root.find(from, for: move.from)?.matches(move.copy) != true {
                throw Unexpected()
            }
            if let old = move.replacing, try root.find(to, for: move.to)?.matches(old) != true { throw Unexpected() }
            try inFolder(of: to, for: move.to) {
                if move.replacing == nil {
                    try root.renameToFreeName(from, to, for: move.to)
                } else {
                    try root.renameOver(from, to, for: move.to)
                }
            }
        } catch let error where Self.needsExplanation(error) {
            switch try state(of: move) {
            case .done: return
            case .blocked(let reason): throw reason
            // Whatever was in the way is gone again, so the next attempt can succeed.
            case .pending: throw error is DestinationError ? error : DestinationError.failed(move.to, errno: EAGAIN)
            }
        }
    }

    private struct Unexpected: Error {}

    private static func needsExplanation(_ error: any Error) -> Bool {
        switch error {
        case is Unexpected, POSIXError.EEXIST, DestinationError.failed: true
        default: false
        }
    }

    /// Finds out from the files alone whether a move has happened, for example after a crash.
    public func state(of move: Move) throws -> Move.State {
        let source = try root.find(path(move.from), for: move.from)
        let target = try root.find(path(move.to), for: move.to)
        guard let source else {
            if target?.matches(move.copy) == true { return .done }
            // For a replacement, the file at the target usually tells more than the missing copy.
            if let old = move.replacing, target?.matches(old) != true {
                return .blocked(.changedOutside(move.to, found: target))
            }
            return .blocked(.changedOutside(move.from, found: nil))
        }
        guard source.matches(move.copy) else { return .blocked(.changedOutside(move.from, found: source)) }
        if let old = move.replacing {
            return target?.matches(old) == true ? .pending : .blocked(.changedOutside(move.to, found: target))
        }
        guard target != nil else { return .pending }
        let path = try path(move.to)
        let name = root.nameOnDisk(path) ?? Array(path.name)
        return .blocked(.nameTaken(move.to, by: String(decoding: name, as: UTF8.self)))
    }

    public func look(at place: DestinationPlace) throws -> FoundItem? {
        try root.find(path(place), for: place)
    }

    /// The path as it is sent to the destination. Throws without a request if the destination cannot keep
    /// the name, so this also serves as a check before anything is copied.
    @discardableResult
    func path(_ place: DestinationPlace) throws -> RelativePath {
        let path = try place.path(), sent = root.sent(path)
        // What fits into `Current` could still be too long once it has to move to `Versions` or `Deleted`.
        if case .current = place, sent.bytes.count > Int(PATH_MAX) - 56 { throw DestinationError.nameTooLong(place) }
        if root.isNetwork {
            for name in sent.components {
                if Self.isTooLong(name) { throw DestinationError.nameTooLong(place) }
                if Self.isReserved(name) { throw DestinationError.nameReserved(place) }
            }
        }
        return path
    }

    /// The limit of 255 bytes holds for the composed form. Besides, a Synology NAS took 504 bytes in the form
    /// that macOS sends, and refused 513.
    private static func isTooLong(_ name: ArraySlice<UInt8>) -> Bool {
        name.count > 255 && (name.count > 504 || String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping.utf8.count > 255)
    }

    /// Names that an SMB server accepts but stores as something else. Noticing it afterwards would take a
    /// listing for every file.
    private static func isReserved(_ name: ArraySlice<UInt8>) -> Bool {
        let base = String(decoding: name.prefix { $0 != UInt8(ascii: ".") }, as: UTF8.self).uppercased()
        if reservedNames.contains(base) { return true }
        // macOS sends these private characters in place of ones like ":", which is what comes back.
        return String(decoding: name, as: UTF8.self).unicodeScalars.contains { (0xF001...0xF029).contains($0.value) }
    }

    private static let reservedNames = Set(["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] })

    // MARK: Folders

    /// Creates a folder in `Current` with its parents. It may exist already.
    ///
    /// Folders get neither the time nor the permissions of the original. Every file moved into them
    /// would change the time, and a read-only folder could not be filled. The catalog has both.
    public func createFolder(_ path: RelativePath) throws {
        try requireClaim()
        let place = DestinationPlace.current(path)
        try ensureFolder(self.path(place), for: place)
    }

    /// Removes a folder from `Current` if it is empty. Returns false if something is left in it. The file
    /// in which Finder keeps its view settings does not count, or folders that someone has looked at
    /// would stay forever.
    public func removeFolder(_ path: RelativePath) throws -> Bool {
        let place = DestinationPlace.current(path)
        return try removeFolder(self.path(place), for: place)
    }

    /// Any folder of the set, by its full path.
    func removeFolder(_ full: RelativePath, for place: DestinationPlace) throws -> Bool {
        try requireClaim()
        _ = state.withLock { $0.folders.remove(full) }
        if try removeEmpty(full, place) { return true }
        do {
            guard try root.names(in: full) == [".DS_Store"] else { return false }
        } catch DestinationError.failed(nil, let code) {
            throw DestinationError.failed(place, errno: code)
        }
        try root.remove(full.appending(Array(".DS_Store".utf8)), for: place)
        return try removeEmpty(full, place)
    }

    private func removeEmpty(_ path: RelativePath, _ place: DestinationPlace) throws -> Bool {
        guard unlinkat(root.descriptor, root.cString(path), AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY) != 0 else { return true }
        switch root.error(errno, place) {
        // Not a folder means that a file has taken its place, or that of a folder above.
        case .failed(_, errno: ENOENT), .failed(_, errno: ENOTDIR): return true
        case .failed(_, errno: ENOTEMPTY), .failed(_, errno: EEXIST): return false
        case let error: throw error
        }
    }

    /// Runs `work` once the parent folder exists. If a folder was removed since it was last seen, the
    /// first attempt fails and everything known about folders is forgotten.
    func inFolder<Value>(of path: RelativePath, for place: DestinationPlace, _ work: () throws -> Value) throws -> Value {
        try ensureFolder(path.parent!, for: place)
        do {
            return try work()
        } catch DestinationError.failed(_, errno: ENOENT) {
            state.withLock { $0.folders.removeAll() }
            try ensureFolder(path.parent!, for: place)
            return try work()
        }
    }

    private func ensureFolder(_ path: RelativePath, for place: DestinationPlace) throws {
        if state.withLock({ $0.folders.contains(path) }) { return }
        if try !isFolder(path, for: place) {
            guard let parent = path.parent else { throw DestinationError.damaged(path.description) }
            try ensureFolder(parent, for: place)
            // mkdirat would follow a link on the way, so it starts from the opened parent.
            let folder = try root.folder(parent, for: place)
            if root.makeFolder(path, in: folder) != 0 {
                guard errno == EEXIST else { throw root.error(errno, place) }
                // Another thread may have been faster. If not, the name exists in a form that cannot be opened.
                guard try isFolder(path, for: place) else {
                    throw DestinationError.nameTaken(place, by: String(decoding: path.name, as: UTF8.self))
                }
            }
        }
        _ = state.withLock { $0.folders.insert(path) }
    }

    /// Throws if something else has the name, also a folder with another spelling: two folders of the
    /// source must not be merged silently.
    private func isFolder(_ path: RelativePath, for place: DestinationPlace) throws -> Bool {
        let folder = root.openFolder(path)
        guard folder >= 0 else {
            switch root.error(errno, place) {
            case .failed(_, errno: ENOENT): return false
            case .failed(_, errno: ENOTDIR):
                throw DestinationError.nameTaken(place, by: String(decoding: path.name, as: UTF8.self))
            case let error: throw error
            }
        }
        close(folder)
        // Differences in Unicode form are left to the planner. Some file systems and servers change the
        // form themselves, so here they prove nothing.
        if !isCaseSensitive, let name = root.nameOnDisk(path).map({ String(decoding: $0, as: UTF8.self) }) {
            let wanted = String(decoding: path.name, as: UTF8.self)
            if name != wanted, looseSpelling(name) == looseSpelling(wanted) { throw DestinationError.nameTaken(place, by: name) }
        }
        return true
    }
}
