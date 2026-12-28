import CryptoKit
import Foundation

/// Metadata of one file as named text values, so that two moments can be compared and logged.
struct Facts: Sendable, Equatable {
    var values: [String: String] = [:]

    var xattrNames: [String] { values.keys.filter { $0.hasPrefix(Self.xattr) }.map { String($0.dropFirst(Self.xattr.count)) }.sorted() }
    static let xattr = "xattr "

    /// Reads metadata only. With `xattrValues`, a digest of each value is kept to notice changes.
    static func read(_ path: String, xattrValues: Bool = false) throws -> Facts {
        let info = try lstatFile(path)
        var facts = Facts()
        facts.values = [
            "dataless": String(isDataless(info)),
            "flags": "0x" + String(info.st_flags, radix: 16),
            "blocks": String(info.st_blocks),
            "size": String(info.st_size),
            "mtime": time(info.st_mtimespec),
            "ctime": time(info.st_ctimespec),
            "birthtime": time(info.st_birthtimespec),
            "inode": String(info.st_ino),
            "mode": String(info.st_mode, radix: 8),
        ]
        do {
            for name in try listXattrs(path) {
                facts.values[xattr + name] = xattrValues ? xattrDigest(path, name) : "present"
            }
        } catch {
            facts.values["xattr listing"] = describe(error)
        }
        return facts
    }

    func merging(_ other: Facts) -> Facts {
        Facts(values: values.merging(other.values) { first, _ in first })
    }

    struct Difference: Sendable, Equatable {
        var changed: [String] = []
        var same: [String] = []
        var lines: [String] = []
    }

    func difference(to later: Facts) -> Difference {
        var result = Difference()
        for key in Set(values.keys).union(later.values.keys).sorted() {
            let old = values[key], new = later.values[key]
            if old == new {
                result.same.append(key)
                continue
            }
            result.changed.append(key)
            if key.hasPrefix(Self.xattr), old != nil, new != nil {
                result.lines.append("\(key): value changed")
            } else if key.hasPrefix(Self.xattr) {
                result.lines.append("\(key): \(old == nil ? "added" : "removed")")
            } else {
                result.lines.append("\(key): \(old ?? "absent") -> \(new ?? "absent")")
            }
        }
        return result
    }

    /// One line with the plain values and the attribute names, without attribute values.
    var text: String {
        let plain = values.filter { !$0.key.hasPrefix(Self.xattr) }.sorted { $0.key < $1.key }
        return (plain.map { "\($0.key)=\($0.value)" } + ["xattrs=[\(xattrNames.joined(separator: ", "))]"]).joined(separator: " ")
    }

    private static func time(_ value: timespec) -> String {
        "\(value.tv_sec)." + String(format: "%09d", value.tv_nsec)
    }

    private static func xattrDigest(_ path: String, _ name: String) -> String {
        do { return SHA256.hash(data: try readXattr(path, name)).hex } catch { return describe(error) }
    }
}

extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

func isDataless(_ info: stat) -> Bool { info.st_flags & UInt32(SF_DATALESS) != 0 }

func lstatFile(_ path: String) throws -> stat {
    var info = stat()
    guard lstat(path, &info) == 0 else { throw ProbeError.posix("lstat", errno) }
    return info
}

func listXattrs(_ path: String) throws -> [String] {
    // Another process can add an attribute between the two calls, which makes the buffer too small.
    for _ in 0..<5 {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { throw ProbeError.posix("listxattr", errno) }
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        let read = listxattr(path, &buffer, size, XATTR_NOFOLLOW)
        if read < 0 {
            if errno == ERANGE { continue }
            throw ProbeError.posix("listxattr", errno)
        }
        return buffer.prefix(read).split(separator: 0)
            .map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }.sorted()
    }
    throw ProbeError.posix("listxattr", ERANGE)
}

func readXattr(_ path: String, _ name: String) throws -> Data {
    let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
    guard size >= 0 else { throw ProbeError.posix("getxattr", errno) }
    guard size > 0 else { return Data() }
    var data = Data(count: size)
    let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
    guard read >= 0 else { throw ProbeError.posix("getxattr", errno) }
    return data.prefix(read)
}

func sha256(_ path: String) throws -> String {
    let file = open(path, O_RDONLY | O_CLOEXEC)
    guard file >= 0 else { throw ProbeError.posix("open", errno) }
    defer { close(file) }
    var hash = SHA256()
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while true {
        let count = read(file, &buffer, buffer.count)
        if count < 0 {
            if errno == EINTR { continue }
            throw ProbeError.posix("read", errno)
        }
        if count == 0 { return hash.finalize().hex }
        buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
    }
}

/// Resource values from Foundation. Always built from a new URL, because a URL caches its values.
enum CloudFacts {
    static let status = "downloadingStatus"
    static let uploaded = "isUploaded"
    static let ubiquitous = "isUbiquitous"

    static var keys: [(URLResourceKey, String)] {
        var keys: [(URLResourceKey, String)] = [
            (.isUbiquitousItemKey, ubiquitous),
            (.ubiquitousItemDownloadingStatusKey, status),
            (.ubiquitousItemIsDownloadingKey, "isDownloading"),
            (.ubiquitousItemDownloadRequestedKey, "downloadRequested"),
            (.ubiquitousItemDownloadingErrorKey, "downloadingError"),
            (.ubiquitousItemIsUploadedKey, uploaded),
            (.ubiquitousItemIsUploadingKey, "isUploading"),
            (.ubiquitousItemUploadingErrorKey, "uploadingError"),
            (.ubiquitousItemHasUnresolvedConflictsKey, "hasConflicts"),
            (.ubiquitousItemIsExcludedFromSyncKey, "excludedFromSync"),
            (.isHiddenKey, "isHidden"),
        ]
        if #available(macOS 26.0, *) {
            keys += [(.ubiquitousItemIsSyncPausedKey, "syncPaused"), (.ubiquitousItemSupportedSyncControlsKey, "syncControls")]
        }
        return keys
    }

    static func read(_ path: String) throws -> Facts {
        let values = try URL(fileURLWithPath: path).resourceValues(forKeys: Set(keys.map(\.0))).allValues
        var facts = Facts()
        for (key, name) in keys {
            guard let value = values[key] else { continue }
            // A set of options, whose value 1 would otherwise be shown as true.
            facts.values[name] = name == "syncControls" ? String(describing: value) : text(value)
        }
        return facts
    }

    static func text(_ value: Any) -> String {
        if let error = value as? NSError { return describe(error) }
        if let flag = value as? Bool { return String(flag) }
        if let status = value as? URLUbiquitousItemDownloadingStatus { return short(status.rawValue) }
        if let string = value as? String { return short(string) }
        return String(describing: value)
    }

    private static func short(_ status: String) -> String {
        status.replacingOccurrences(of: "NSURLUbiquitousItemDownloadingStatus", with: "")
    }
}
