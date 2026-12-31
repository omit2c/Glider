import Foundation

/// Who has the contents of a file that is only online.
///
/// macOS treats all of them alike. Glider has to tell them apart because one can be away while another works, and
/// because the user wants to know which one it is.
public struct CloudService: Hashable, Sendable {
    /// The way the user knows it. Never translated.
    public let name: String

    public static let iCloud = CloudService(name: "iCloud")
    public static let oneDrive = CloudService(name: "OneDrive")

    /// iCloud may refuse a release for good. The apps of other services have to be running for it, so that a refusal can
    /// be over a moment later, see `docs/decisions/0008-onedrive.md`.
    var mayRefuseForNow: Bool { self != .iCloud }

    private init(name: String) { self.name = name }

    /// Tells by the place of a file or folder. macOS keeps the folders of other services in `~/Library/CloudStorage`, as
    /// `OneDrive-Personal` for example. Everything else can only be in iCloud, such as the desktop.
    public init(path: String) {
        guard let range = path.range(of: "/Library/CloudStorage/"),
              let name = path[range.upperBound...].split(separator: "/").first?.split(separator: "-").first
        else { self = .iCloud; return }
        self.init(name: String(name))
    }
}

extension Preset {
    /// Of everything it backs up, without duplicates. Never empty, because files may get to iCloud at any time.
    public var cloudServices: [CloudService] {
        var found: [CloudService] = []
        for source in sources {
            let service = source.folder.map { CloudService(path: $0.lastKnownPath) } ?? .iCloud
            if !found.contains(service) { found.append(service) }
        }
        return found.isEmpty ? [.iCloud] : found
    }

    /// `path` starts with the name of the source.
    public func cloudService(of path: RelativePath) -> CloudService {
        let parts = "\(path)".split(separator: "/", maxSplits: 1)
        guard let folder = sources.first(where: { $0.folderName == parts[0] })?.folder else { return .iCloud }
        return CloudService(path: ([folder.lastKnownPath] + parts.dropFirst().map(String.init)).joined(separator: "/"))
    }
}
