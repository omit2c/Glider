import Foundation

/// Walks one source on the current thread.
struct SourceWalk {
    private typealias Node = UnsafeMutablePointer<FTSENT>
    private struct Canceled: Error {}

    private struct Folder {
        let path: RelativePath
        let decision: RuleDecision
    }

    private(set) var isComplete = true
    private let source: ScanSource
    private let matcher: RuleMatcher
    private let channel: ScanChannel
    private var suggestions: SuggestionFinder
    private var folders: [Folder] = []
    private var packages = PackageNames()

    init(source: ScanSource, matcher: RuleMatcher, thresholds: SuggestionThresholds, channel: ScanChannel) {
        self.source = source
        self.matcher = matcher
        self.channel = channel
        suggestions = SuggestionFinder(thresholds: thresholds)
    }

    /// Returns false if the scan was canceled.
    mutating func run() -> Bool {
        do {
            try walk()
            return true
        } catch {
            return false
        }
    }

    private mutating func walk() throws(Canceled) {
        // `path` has no trailing slash. With one, a source that is a link would be followed.
        let path = source.url.path.inSystemForm
        var root = stat()
        guard lstat(path, &root) == 0 else { return try unreadable(source.name, errno) }
        guard root.st_mode & S_IFMT == S_IFDIR else { return try unreadable(source.name, ENOTDIR) }

        guard let start = strdup(path) else { return try unreadable(source.name, ENOMEM) }
        defer { free(start) }
        var starts: [UnsafeMutablePointer<CChar>?] = [start, nil]
        // Without FTS_NOCHDIR, fts would change the working folder of the whole process.
        guard let tree = fts_open(&starts, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return try unreadable(source.name, errno) }
        defer { fts_close(tree) }

        var opened: RelativePath?
        while true {
            errno = 0
            let next = fts_read(tree)
            let code = errno
            // If the listing of a folder breaks off in the middle, fts returns the names it got and
            // tells nobody. Only errno gives it away. ENOTSUP is harmless: fts then reads the folder
            // in another way.
            if let opened, next.map({ Int32($0.pointee.fts_info) != FTS_DNR }) ?? false, code != 0, code != ENOTSUP {
                try unreadable(opened, code)
            }
            opened = nil
            guard let node = next else {
                if code != 0 { try unreadable(folders.last?.path ?? source.name, code) }
                break
            }
            if try visit(node, volume: root.st_dev) {
                opened = folders.last?.path
            } else if Int32(node.pointee.fts_info) == FTS_D {
                fts_set(tree, node, FTS_SKIP)
            }
        }

        // If the source was unmounted or replaced, the listing above may belong to something else.
        var end = stat()
        if lstat(path, &end) != 0 {
            try unreadable(source.name, errno)
        } else if end.st_dev != root.st_dev || end.st_ino != root.st_ino {
            try unreadable(source.name, ESTALE)
        }
    }

    /// Returns true if the node is a folder to be entered.
    private mutating func visit(_ node: Node, volume: dev_t) throws(Canceled) -> Bool {
        let kind = Int32(node.pointee.fts_info)
        switch kind {
        case FTS_DP, FTS_DNR, FTS_ERR:
            // fts also returns to folders that were skipped.
            guard node.pointee.fts_number == Self.entered, let folder = folders.popLast() else { return false }
            let suggestion = suggestions.leave()
            if kind != FTS_DP {
                try unreadable(folder.path, node.pointee.fts_errno)
            } else if let suggestion {
                try send(.suggestion(suggestion))
            }
            return false
        default: break
        }

        let isSource = node.pointee.fts_level == FTS_ROOTLEVEL
        guard let path = isSource ? source.name : try? folders.last?.path.appending(Self.name(of: node)) else {
            try unreadable(folders.last?.path ?? source.name, EINVAL)
            return false
        }
        guard kind != FTS_NS, let info = node.pointee.fts_statp?.pointee else {
            // The type is unknown, so this may be a whole folder that vanished.
            try unreadable(path, node.pointee.fts_errno)
            return false
        }
        let isFolder = kind == FTS_D || kind == FTS_DC
        let decision = isSource ? .include : matcher.decision(for: path, isFolder: isFolder, parent: folders.last?.decision ?? .include)
        if decision == .exclude {
            try send(.skipped(path, .excluded))
            return false
        }
        switch kind {
        case FTS_D where info.st_dev != volume: try send(.skipped(path, .otherVolume))
        case FTS_D where info.st_flags & FileFacts.offloadedFlags != 0 && !isSource && decision == .include
            && packages.isPackage(path.name):
            try send(.offloadedPackage(ScannedEntry(path: path, facts: FileFacts(info, kind: .folder))))
        case FTS_D:
            try send(.entry(ScannedEntry(path: path, facts: FileFacts(info, kind: .folder))))
            node.pointee.fts_number = Self.entered
            folders.append(Folder(path: path, decision: decision))
            // Whoever looks into a single folder wants to know about that one, too.
            suggestions.enter(path, canBeSuggested: (!isSource || path.parent != nil) && decision == .include)
            return true
        case FTS_DC: try send(.skipped(path, .loop))
        case FTS_F, FTS_SL:
            try send(.entry(ScannedEntry(path: path, facts: FileFacts(info, kind: kind == FTS_F ? .file : .link))))
            suggestions.addFile(size: info.st_size)
        default: try send(.skipped(path, .specialFile))
        }
        return false
    }

    private static let entered = 1

    private static func name(of node: Node) -> [UInt8] {
        let start = UnsafeRawPointer(node) + MemoryLayout<FTSENT>.offset(of: \.fts_name)!
        return Array(UnsafeRawBufferPointer(start: start, count: Int(node.pointee.fts_namelen)))
    }

    private mutating func unreadable(_ path: RelativePath, _ code: Int32) throws(Canceled) {
        isComplete = false
        try send(.unreadable(path, errno: code))
    }

    private func send(_ event: ScanEvent) throws(Canceled) {
        guard channel.send(event) else { throw Canceled() }
    }
}

extension FinderFlags {
    init(system flags: UInt32) {
        self = []
        if flags & UInt32(UF_HIDDEN) != 0 { insert(.hidden) }
        if flags & UInt32(UF_IMMUTABLE) != 0 { insert(.locked) }
    }

    var system: UInt32 { (contains(.hidden) ? UInt32(UF_HIDDEN) : 0) | (contains(.locked) ? UInt32(UF_IMMUTABLE) : 0) }
}

extension FileFacts {
    init(_ info: stat, kind: FileKind) {
        self.init(
            kind: kind, size: info.st_size, modifiedNanoseconds: Self.nanoseconds(info.st_mtimespec),
            statusChangedNanoseconds: Self.nanoseconds(info.st_ctimespec), inode: info.st_ino, mode: info.st_mode,
            isOffloaded: info.st_flags & Self.offloadedFlags != 0,
            // Volumes without creation dates report one of these.
            createdNanoseconds: [0, -1].contains(info.st_birthtimespec.tv_sec) ? nil : Self.nanoseconds(info.st_birthtimespec),
            finderFlags: FinderFlags(system: info.st_flags)
        )
    }

    #if DEBUG
    /// Only macOS itself can offload a file. `FakeCloud` marks its files with a flag that means nothing on
    /// a file, so that tests can cover everything from the scan to the release.
    package static let offloadedFlags = UInt32(SF_DATALESS) | UInt32(UF_OPAQUE)
    #else
    package static let offloadedFlags = UInt32(SF_DATALESS)
    #endif

    /// Some servers send absurd dates. They are cut off instead of crashing the scan.
    private static func nanoseconds(_ time: timespec) -> Int64 {
        let (seconds, overflow) = Int64(time.tv_sec).multipliedReportingOverflow(by: 1_000_000_000)
        guard !overflow else { return time.tv_sec < 0 ? .min : .max }
        let (sum, tooLarge) = seconds.addingReportingOverflow(Int64(time.tv_nsec))
        return tooLarge ? .max : sum
    }
}
