import Foundation

/// Gives up the local copy of a file that Glider has downloaded, once its backup is certain.
///
/// Every condition of the design is checked again right before the release, and any doubt keeps the copy.
/// That Glider may touch the file at all is decided earlier: see `CloudSession.download`.
struct CopyRelease: Sendable {
    /// How sure it is that a published copy survives a power failure.
    enum Proof: Sendable {
        /// The volume has flushed contents and moves before the catalog learned of them.
        case flushed
        /// A server cannot flush moves. The contents were flushed while they were staged, and reading the
        /// published copy back shows that the server has the right ones at the right path.
        case readBack
        /// Neither works, so nothing is released.
        case none
    }

    enum Outcome: Sendable {
        /// With what the source says about the file now.
        case released(FileFacts)
        case kept(RunReport.KeptReason)
    }

    let session: CloudSession
    let store: DestinationStore
    let proof: Proof
    let source: ScanSource
    /// The full path.
    let path: RelativePath
    /// As the catalog has recorded it.
    let version: Catalog.Version
    let patience: Duration
    /// Set for a package, which macOS only releases as a whole: its folder when the contents were compared.
    /// `path` and `version` are those of the folder then.
    var folder: FileFacts?

    private var kind: FileKind { folder == nil ? .file : .folder }

    // MARK: At the destination

    /// Returns nothing if the recorded copy is in `Current`, or else the reason to keep the local one. Errors
    /// concern the whole destination.
    func doubt(_ job: IOJob) throws -> RunReport.KeptReason? {
        guard version.kind == .file, version.sha256 != nil, let copy = version.destination else { return .copyNotConfirmed }
        do {
            switch proof {
            case .flushed: return try store.look(at: .current(path))?.matches(copy) == true ? nil : .copyNotConfirmed
            case .readBack:
                return switch try store.readBack(version, at: .current(path), checkpoint: job.checkpoint) {
                case .intact: nil
                case .damaged: .copyDamaged
                case .different: .copyNotConfirmed
                }
            case .none: return .copyNotConfirmed
            }
        } catch where RunReport.Reason(error) != nil {
            return .copyNotConfirmed
        }
    }

    // MARK: At the source

    /// The other half, tried again later if iCloud is not ready yet.
    func attempt(_ job: IOJob, _ watch: SourceWatch, _ hook: (RunPoint) throws -> Void) throws -> Outcome {
        guard session.mode == .saveSpace, let download = session.download(path) else { return .kept(.wasLocal) }
        guard let url = source.url(of: path) else { return .kept(.sourceChanged) }
        do {
            let checked: FileFacts
            if let folder { checked = folder } else {
                guard let facts = try factsIfUnchanged(since: download.facts, job, watch) else { return .kept(.sourceChanged) }
                checked = facts
            }
            try hook(.releasing(path))
            // The last look comes as late as possible. What changes after it is not in iCloud yet, and then
            // macOS refuses.
            let before = try watch.waiting { try SourceFile.facts(of: path, in: source, kind: kind) }
            // macOS may have offloaded a package by itself, which leaves another folder.
            if folder != nil, before.isOffloaded { return .released(before) }
            guard folder == nil ? before.isUnchanged(since: checked) : before.isUnchangedExceptStatus(since: checked)
            else { return .kept(.sourceChanged) }
            // The same for a file. There is nothing left to do.
            if before.isOffloaded { return .released(before) }
            let state = try watch.waiting { try session.access.state(of: url) }
            // Stays true for about half a second after the contents have arrived.
            guard !state.isDownloading else { return .kept(.stillDownloading) }
            guard state.isUploaded, !state.hasConflict else { return .kept(.notUploaded) }
            try job.checkpoint()
            try watch.waiting { try session.access.release(url) }
            guard let after = try waitUntilOffloaded(watch) else { return .kept(.refused("no effect")) }
            return .released(after)
        } catch let error as SourceError {
            if case .failed(_, let code) = error { return .kept(.refused("error \(code)")) }
            return .kept(.sourceChanged)
        } catch where !(error is CancellationError) {
            return .kept(.refused(CloudError.describe(error)))
        }
    }

    /// The file is still the one in the backup and still what iCloud had before the download. If only its
    /// status changed, the contents and attributes decide.
    private func factsIfUnchanged(since offloaded: FileFacts, _ job: IOJob, _ watch: SourceWatch) throws -> FileFacts? {
        let facts = try watch.waiting { try SourceFile.facts(of: path, in: source) }
        guard offloaded.hasContents(of: version), facts.hasContents(of: version) else { return nil }
        if facts.isOffloaded { return facts }
        if facts.inode == version.sourceInode, facts.statusChangedNanoseconds == version.sourceStatusChangedNanoseconds {
            return facts
        }
        return try contentsIfUnchanged(job, watch)
    }

    /// Reads the whole file.
    func contentsIfUnchanged(_ job: IOJob, _ watch: SourceWatch) throws -> FileFacts? {
        let file = try SourceFile(path, in: source, watch: watch)
        guard file.attributesChecksum() == version.attributesSHA256,
              try file.checksum(checkpoint: job.checkpoint) == version.sha256
        else { return nil }
        return file.facts
    }

    private func waitUntilOffloaded(_ watch: SourceWatch) throws -> FileFacts? {
        var waited = Duration.zero
        while true {
            let facts = try watch.waiting { try SourceFile.facts(of: path, in: source, kind: kind) }
            if facts.isOffloaded { return facts }
            if waited > patience { return nil }
            usleep(50_000)
            waited += .milliseconds(50)
        }
    }
}

extension FileFacts {
    /// Compares what a download and a release leave alone.
    fileprivate func hasContents(of version: Catalog.Version) -> Bool {
        kind == version.kind && hasSizeAndTime(of: version) && mode == version.mode
    }
}

extension Preset {
    /// Where an item is on this Mac, or was. `path` starts with the folder name of its source. Can block.
    public func url(of path: RelativePath) -> URL? {
        guard let name = path.andParents.last(where: { $0.parent == nil }),
              let source = sources.first(where: { $0.folderName == name.description }),
              let folder = source.folder?.locate()
        else { return nil }
        return path == name ? folder : ScanSource(name: name, url: folder).url(of: path)
    }
}

extension ScanSource {
    /// For calls that need a URL. Returns nothing for a name that is not valid text, because its URL could
    /// name another file.
    func url(of path: RelativePath) -> URL? {
        guard path.isInside(name), let below = path.belowSource, let text = String(validating: below.bytes, as: UTF8.self)
        else { return nil }
        return URL(filePath: url.path + "/" + text, directoryHint: .notDirectory)
    }
}
