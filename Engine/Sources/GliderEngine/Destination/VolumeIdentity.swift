import Foundation

/// Tells an expected volume from the local folder that remains when it is not mounted.
public enum VolumeIdentity: Codable, Hashable, Sendable {
    case local(uuid: String?)
    /// Without the server, because the same share can be mounted by its Bonjour name, host name or
    /// address. Which share it really is follows from the identifier of the backup set.
    case network(share: String)

    /// The volume a folder is on.
    public init(of folder: URL) throws {
        let descriptor = open(folder.path.inSystemForm, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw DestinationError.opening(errno) }
        defer { close(descriptor) }
        try self.init(descriptor: descriptor)
    }

    init(descriptor: Int32) throws {
        var info = statfs()
        guard fstatfs(descriptor, &info) == 0 else { throw DestinationError.failed(nil, errno: errno) }
        if info.f_flags & UInt32(MNT_LOCAL) == 0 {
            self.init(mountedFrom: withUnsafeBytes(of: info.f_mntfromname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            })
        } else {
            self = .local(uuid: Self.uuid(descriptor))
        }
    }

    init(mountedFrom name: String) {
        // SMB uses "//user@server/share". The user name must not end up in a preset.
        let parts = name.split(separator: "/", maxSplits: 1)
        let share = name.hasPrefix("//") && parts.count == 2 ? String(parts[1]) : name
        self = .network(share: share.lowercased())
    }

    private static func uuid(_ descriptor: Int32) -> String? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)
        // The answer starts with its own length in four bytes.
        var answer = [UInt8](repeating: 0, count: 4 + MemoryLayout<uuid_t>.size)
        guard fgetattrlist(descriptor, &request, &answer, answer.count, 0) == 0 else { return nil }
        return NSUUID(uuidBytes: Array(answer[4...])).uuidString
    }
}
