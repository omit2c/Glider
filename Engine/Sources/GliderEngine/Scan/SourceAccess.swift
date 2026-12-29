import Foundation

/// Everything a run needs from one source, whatever it is made of.
///
/// All calls can block. `scan` belongs on a thread of its own, the others on an `IOThreadPool`. All paths start with
/// the name of the source.
protocol SourceAccess: Sendable {
    /// The unique folder name at the destination.
    var name: RelativePath { get }
    /// Only for a source that is a folder on this Mac. File packages, links and releasing downloads exist only there.
    var folder: ScanSource? { get }
    /// A place on the volume that downloads fill up.
    var downloadPlace: URL { get }

    /// Tells whether this is still the same source. Without an identity, `errno` says why it cannot be opened.
    func find() -> (identity: SourceIdentity?, errno: Int32)
    /// Sends what there is, starting with the source itself. Returns nothing if nobody listens any more, and
    /// otherwise whether everything could be read.
    func scan(_ matcher: RuleMatcher, _ thresholds: SuggestionThresholds, to channel: ScanChannel) -> Bool?
    /// Can take long if the contents have to be fetched from somewhere first. Then `checkpoint` is called again and again.
    /// A folder never downloads anything here and needs no room.
    func open(_ path: RelativePath, watch: SourceWatch, _ room: CopyRoom?, checkpoint: () throws -> Void) throws -> SourceFile
    /// What the source says about a file or folder, without opening it.
    func facts(of path: RelativePath, kind: FileKind) throws -> FileFacts
    /// True only if the source can be opened and has nothing at this path.
    func isMissing(_ path: RelativePath) -> Bool
    /// What a backup does not keep of a folder.
    func losses(ofFolder path: RelativePath) -> Set<MetadataLoss>
}

/// What a source may do to get at contents that are not simply there.
struct CopyRoom: Sendable {
    /// How large the file may become on this Mac.
    let bytes: Int64
    /// Whether the contents may come from iCloud. Otherwise it is an error if they are only there.
    let isDownload: Bool
}

/// Together, both tell a source from another one that has taken its place.
struct SourceIdentity: Hashable, Sendable {
    let volumeID: String?
    let rootID: String
}

/// A folder on this Mac or on a volume that is mounted.
struct FolderAccess: SourceAccess {
    let source: ScanSource

    init(_ source: ScanSource) { self.source = source }

    var name: RelativePath { source.name }
    var folder: ScanSource? { source }
    var downloadPlace: URL { source.url }

    func find() -> (identity: SourceIdentity?, errno: Int32) {
        let descriptor = Darwin.open(source.url.path.inSystemForm, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return (nil, errno) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return (nil, errno) }
        let volume: String? = switch try? VolumeIdentity(descriptor: descriptor) {
        case .local(let uuid): uuid
        case .network(let share): "share:\(share)"
        case nil: nil
        }
        return (SourceIdentity(volumeID: volume, rootID: String(info.st_ino)), 0)
    }

    func scan(_ matcher: RuleMatcher, _ thresholds: SuggestionThresholds, to channel: ScanChannel) -> Bool? {
        var walk = SourceWalk(source: source, matcher: matcher, thresholds: thresholds, channel: channel)
        return walk.run() ? walk.isComplete : nil
    }

    func open(_ path: RelativePath, watch: SourceWatch, _ room: CopyRoom?, checkpoint: () throws -> Void) throws -> SourceFile {
        try SourceFile(path, in: source, watch: watch)
    }

    func facts(of path: RelativePath, kind: FileKind) throws -> FileFacts { try SourceFile.facts(of: path, in: source, kind: kind) }

    func isMissing(_ path: RelativePath) -> Bool { SourceFile.isMissing(path, in: source) }

    func losses(ofFolder path: RelativePath) -> Set<MetadataLoss> { SourceFile.lossesOfFolder(path, in: source) }
}
