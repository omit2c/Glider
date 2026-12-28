import Foundation

/// A path below a source or backup folder, compared byte by byte.
///
/// Swift's `String` treats the composed and decomposed spelling of "é" as equal. File systems may
/// not, so paths are never compared as strings.
public struct RelativePath: Hashable, Sendable {
    public let bytes: [UInt8]

    public init(validating bytes: [UInt8]) throws(PathError) {
        guard !bytes.isEmpty else { throw .empty }
        guard !bytes.contains(0) else { throw .invalidComponent }
        for part in bytes.split(separator: Self.slash, omittingEmptySubsequences: false) {
            if part.isEmpty || part.elementsEqual(".".utf8) || part.elementsEqual("..".utf8) {
                throw .invalidComponent
            }
        }
        self.bytes = bytes
    }

    public init(_ string: String) throws(PathError) {
        try self.init(validating: Array(string.utf8))
    }

    private init(trusted bytes: [UInt8]) {
        self.bytes = bytes
    }

    static let slash = UInt8(ascii: "/")

    public var components: [ArraySlice<UInt8>] { bytes.split(separator: Self.slash) }
    public var name: ArraySlice<UInt8> { components.last! }

    public var parent: RelativePath? {
        guard let cut = bytes.lastIndex(of: Self.slash) else { return nil }
        return RelativePath(trusted: Array(bytes[..<cut]))
    }

    public func appending(_ name: [UInt8]) throws(PathError) -> RelativePath {
        guard !name.contains(Self.slash) else { throw .invalidComponent }
        return try RelativePath(validating: bytes + [Self.slash] + name)
    }

    /// Two valid paths joined by a slash are a valid path.
    public func appending(_ path: RelativePath) -> RelativePath {
        RelativePath(trusted: bytes + [Self.slash] + path.bytes)
    }

    /// True for the folder itself and everything below it. `ab` is not inside `a`.
    public func isInside(_ folder: RelativePath) -> Bool {
        guard bytes.starts(with: folder.bytes) else { return false }
        return bytes.count == folder.bytes.count || bytes[folder.bytes.count] == Self.slash
    }

    // MARK: Unicode forms

    /// The form in which macOS itself sends names to servers and lists them. Mostly decomposed (NFD), but a
    /// few characters stay as they are.
    var inSystemForm: RelativePath {
        guard bytes.contains(where: { $0 >= 0x80 }), let text = String(validating: bytes, as: UTF8.self) else { return self }
        return RelativePath(trusted: Array(text.inSystemForm.utf8))
    }
}

extension RelativePath: Comparable {
    public static func < (left: RelativePath, right: RelativePath) -> Bool {
        left.bytes.lexicographicallyPrecedes(right.bytes)
    }
}

extension RelativePath: CustomStringConvertible {
    /// For display only. Invalid UTF-8 is replaced, so never build a path from this.
    public var description: String { String(decoding: bytes, as: UTF8.self) }
}

/// Text where possible. Bytes that are not UTF-8 are kept as they are, in an object of their own.
extension RelativePath: Codable {
    private enum Keys: String, CodingKey { case bytes }

    public init(from decoder: any Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            try self.init(text)
        } else {
            try self.init(validating: Array(decoder.container(keyedBy: Keys.self).decode(Data.self, forKey: .bytes)))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        if let text = String(validating: bytes, as: UTF8.self) {
            var value = encoder.singleValueContainer()
            try value.encode(text)
        } else {
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(Data(bytes), forKey: .bytes)
        }
    }
}

public enum PathError: Error { case empty, invalidComponent }

extension String {
    /// See `RelativePath.inSystemForm`. For absolute paths.
    var inSystemForm: String {
        // A character of one byte stays one. The others become at most three times as long.
        var name = [CChar](repeating: 0, count: utf8.count * 4 + 1)
        guard CFStringGetFileSystemRepresentation(self as CFString, &name, name.count) else { return self }
        return String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
