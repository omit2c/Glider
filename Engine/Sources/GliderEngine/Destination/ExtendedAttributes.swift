import CryptoKit
import Foundation

enum AccessControlList {
    /// Servers have lists of their own and answer for every file, so only local volumes count.
    static func exists(on descriptor: Int32) -> Bool {
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              let list = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        var entry: acl_entry_t?
        return acl_get_entry(list, ACL_FIRST_ENTRY.rawValue, &entry) == 0
    }
}

/// The extended attributes of an open file.
struct ExtendedAttributes {
    let descriptor: Int32

    /// Those that belong to the file itself, without the ones macOS manages. Empty if they cannot be read.
    var names: [String]? {
        let length = flistxattr(descriptor, nil, 0, 0)
        if length == 0 { return [] }
        var list = [CChar](repeating: 0, count: max(length, 0))
        guard length > 0, flistxattr(descriptor, &list, list.count, 0) == length else { return nil }
        return list.split(separator: 0).map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }
            .filter { !DestinationStore.isManagedBySystem($0) }
    }

    /// Returns nothing if the value cannot be read. Only an unusually large resource fork gets near the limit.
    func value(of name: String) -> [UInt8]? {
        let size = fgetxattr(descriptor, name, nil, 0, 0, 0)
        guard size >= 0, size <= 64 << 20 else { return nil }
        var value = [UInt8](repeating: 0, count: size)
        return fgetxattr(descriptor, name, &value, size, 0, 0) == size ? value : nil
    }

    /// Changes with every name and value, because new Finder tags change neither the size nor the time of
    /// a file. Empty if there are no attributes.
    func checksum() -> [UInt8]? {
        guard let names, !names.isEmpty else { return nil }
        var hash = SHA256()
        for name in names.sorted() {
            hash.update(data: SHA256.hash(data: Data(name.utf8)).withUnsafeBytes { Data($0) })
            hash.update(data: SHA256.hash(data: value(of: name) ?? []).withUnsafeBytes { Data($0) })
        }
        return Array(hash.finalize())
    }
}
