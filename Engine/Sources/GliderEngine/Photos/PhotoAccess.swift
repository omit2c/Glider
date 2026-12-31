import Foundation

/// One top folder of a photo backup, seen as a source.
struct PhotoAccess: SourceAccess {
    let area: PhotoArea
    let session: PhotoSession

    var name: RelativePath { area.name }
    var folder: ScanSource? { nil }
    /// Contents take their way through a temporary file.
    var downloadPlace: URL { FileManager.default.temporaryDirectory }

    /// Photos does not tell libraries apart. `PhotoSession` finds out by comparing what is in them.
    func find() -> (identity: SourceIdentity?, errno: Int32) {
        do { try session.library.requireAccess() } catch PhotoError.noAccess { return (nil, EPERM) } catch { return (nil, EIO) }
        return (SourceIdentity(volumeID: "photos", rootID: "library"), 0)
    }

    func scan(_ matcher: RuleMatcher, _ thresholds: SuggestionThresholds, to channel: ScanChannel) -> Bool? {
        if let failure = session.failure { return channel.send(.unreadable(name, errno: failure)) ? false : nil }
        let start = ScannedEntry(path: name, facts: .ofPhoto(size: 0, modified: nil, created: nil, kind: .folder))
        guard channel.send(.entry(start)) else { return nil }
        for event in session.events(in: area) { guard channel.send(event) else { return nil } }
        return true
    }

    func facts(of path: RelativePath, kind: FileKind) throws -> FileFacts {
        if let list = session.list(at: path) { return list.facts }
        if let sidecar = try sidecar(at: path) { return sidecar.facts }
        guard let (item, file) = try find(path) else { throw SourceError.missing(path) }
        var facts = item.facts(of: file)
        facts.isOffloaded = try !session.library.isLocal(file, of: item.id)
        return facts
    }

    func open(_ path: RelativePath, watch: SourceWatch, _ room: CopyRoom?, checkpoint: () throws -> Void) throws -> SourceFile {
        let isDownload = room?.isDownload == true
        if let list = session.list(at: path) {
            return try Self.file(path, watch) {
                try $0(list.contents)
                return list.facts
            }
        }
        do {
            if let sidecar = try watch.waiting({ try sidecar(at: path) }) {
                return try Self.file(path, watch) {
                    try $0(sidecar.contents)
                    return sidecar.facts
                }
            }
            guard let (item, file) = try watch.waiting({ try find(path) }) else { throw SourceError.missing(path) }
            // Someone has edited it since the scan, and the room was measured for the old contents.
            if let size = file.size, let room, size > room.bytes { throw SourceError.changed(path) }
            let result = try Self.file(path, watch) { append in
                // A copy that is made again has to look like the first one, whatever date the photo has now.
                var facts = file.role.isOriginal ? session.file(at: path)?.facts ?? item.facts(of: file) : item.facts(of: file)
                facts.isOffloaded = false
                var count: Int64 = 0
                try watch.waiting {
                    try session.library.read(file, of: item.id, downloading: isDownload, waiting: { silence in
                        // Only what the library has waited. So neither a pause nor a sleeping Mac uses up the time.
                        guard silence < session.patience else {
                            throw isDownload ? CloudError.stalled : SourceError.failed(path, errno: ETIMEDOUT)
                        }
                        try checkpoint()
                    }) { part in
                        try checkpoint()
                        count += Int64(part.count)
                        // Otherwise wrong contents could fill up the Mac.
                        if let size = file.size, count > size { throw SourceError.changed(path) }
                        if let room, count > room.bytes { throw CloudError.noSpace }
                        try append(part)
                    }
                }
                if file.size == nil { facts.size = count }
                return facts
            }
            // An edit in between could have changed what was handed out.
            guard let after = try watch.waiting({ try find(path) }), after.item.facts(of: after.file) == item.facts(of: file) else {
                throw SourceError.changed(path)
            }
            return result
        } catch let error as PhotoError {
            throw switch error {
            case .onlyInICloud: isDownload ? CloudError.failed("Photos did not download it") : SourceError.offloaded(path)
            case .missing: SourceError.changed(path)
            case .noAccess: SourceError.failed(path, errno: EPERM)
            case .failed(let answer): isDownload ? CloudError.failed(answer) : SourceError.failed(path, errno: EIO)
            }
        } catch let busy as CloudBusy {
            throw isDownload ? CloudError.busy(busy) : SourceError.failed(path, errno: EIO)
        }
    }

    private struct Found: Error {}

    /// Asks for the contents and takes none of them. That is the only way to find out, and too slow for all files.
    func isHere(_ path: RelativePath, watch: SourceWatch, checkpoint: () throws -> Void) throws -> Bool {
        do {
            guard let (item, file) = try watch.waiting({ try find(path) }) else { throw SourceError.missing(path) }
            try watch.waiting {
                try session.library.read(file, of: item.id, downloading: false, waiting: { silence in
                    guard silence < session.patience else { throw SourceError.failed(path, errno: ETIMEDOUT) }
                    try checkpoint()
                }) { _ in throw Found() }
            }
            return true
        } catch is Found { return true } catch PhotoError.onlyInICloud { return false } catch let error as PhotoError {
            throw SourceError.failed(path, errno: error == .noAccess ? EPERM : EIO)
        } catch is CloudBusy {
            throw SourceError.failed(path, errno: EIO)
        }
    }

    /// `write` returns facts that fit what it has written.
    private static func file(
        _ path: RelativePath, _ watch: SourceWatch, _ write: (_ append: (Data) throws -> Void) throws -> FileFacts
    ) throws -> SourceFile {
        let descriptor: Int32
        do { descriptor = try SourceFile.temporaryFile() } catch { throw failure(path, error.code.rawValue) }
        let facts: FileFacts
        do {
            facts = try write { data in
                try data.withUnsafeBytes { bytes in
                    var written = 0
                    while written < bytes.count {
                        let count = Darwin.write(descriptor, bytes.baseAddress! + written, bytes.count - written)
                        if count >= 0 { written += count } else if errno != EINTR { throw failure(path, errno) }
                    }
                }
            }
        } catch {
            close(descriptor)
            throw error
        }
        return try SourceFile(path, takingOver: descriptor, facts: facts, watch: watch)
    }

    /// About the temporary file.
    private static func failure(_ path: RelativePath, _ code: Int32) -> any Error {
        code == ENOSPC || code == EDQUOT ? CloudError.noSpace : SourceError.failed(path, errno: code)
    }

    /// Looks at the library again, because hours may have passed.
    private func find(_ path: RelativePath) throws -> (item: PhotoItem, file: PhotoFile)? {
        guard let owner = session.owner(of: path), let item = try session.library.item(owner.item),
              let file = PhotoNames.keys(of: item).first(where: { $0.key == owner.key })?.file
        else { return nil }
        return (item, file)
    }

    /// What it says now. Nothing if the path belongs to something else, or if the photo is gone.
    private func sidecar(at path: RelativePath) throws -> (contents: Data, facts: FileFacts)? {
        guard session.settings.writesSidecars, let owner = session.owner(of: path), owner.key.role.isSidecar,
              let item = try session.library.item(owner.item), PhotoNames.keys(of: item).contains(where: { $0.key == owner.key.owner }),
              let contents = PhotoSidecar.contents(of: item) else { return nil }
        var facts = session.file(at: path)?.facts ?? .ofPhoto(size: 0, modified: .now, created: nil)
        facts.size = Int64(contents.count)
        return (contents, facts)
    }

    /// Only for files that the look has not found, so this is about what has come back since.
    func isMissing(_ path: RelativePath) -> Bool {
        do { return try session.list(at: path) == nil && sidecar(at: path) == nil && find(path) == nil } catch { return false }
    }

    func losses(ofFolder path: RelativePath) -> Set<MetadataLoss> { [] }
}
