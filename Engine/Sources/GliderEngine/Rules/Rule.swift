import Foundation

/// One reason to leave something out of a backup.
public struct Rule: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public var isEnabled: Bool
    public var kind: Kind

    public init(id: String = UUID().uuidString, isEnabled: Bool = true, kind: Kind) {
        self.id = id
        self.isEnabled = isEnabled
        self.kind = kind
    }

    /// `RuleMatcher` describes exactly what each kind matches.
    public enum Kind: Hashable, Sendable {
        /// One file or folder. The path starts with the name of its source, like all scanned paths.
        case path(RelativePath)
        /// Folders with this name at any level.
        case folderName(String)
        /// The part of a name after its last dot, with or without a leading dot.
        case fileExtension(String)
        case pattern(String)
    }

    /// A malformed rule matches nothing.
    public var isValid: Bool {
        switch kind {
        case .path: true
        case .folderName(let name): (try? RelativePath(name))?.components.count == 1
        case .fileExtension(let text): !Self.bareExtension(text).isEmpty && !Self.bareExtension(text).contains { $0 == "." || $0 == "/" }
        case .pattern(let text): !text.isEmpty && !text.split(separator: "/", omittingEmptySubsequences: false).contains("")
        }
    }

    static func bareExtension(_ text: String) -> Substring { text.first == "." ? text.dropFirst() : text[...] }
}

extension Rule.Kind: Codable {
    private enum Keys: String, CodingKey { case type, value }
    private enum Name: String, Codable { case path, folderName, fileExtension, pattern }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        let value = try values.decode(String.self, forKey: .value)
        switch try values.decode(Name.self, forKey: .type) {
        case .path:
            guard let path = try? RelativePath(value) else {
                throw DecodingError.dataCorruptedError(forKey: .value, in: values, debugDescription: "Unsafe path")
            }
            self = .path(path)
        case .folderName: self = .folderName(value)
        case .fileExtension: self = .fileExtension(value)
        case .pattern: self = .pattern(value)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        let (name, value): (Name, String)
        switch self {
        case .path(let path):
            // Text would silently replace invalid bytes, and the rule would then name another path.
            guard let text = String(validating: path.bytes, as: UTF8.self) else {
                throw EncodingError.invalidValue(path, .init(codingPath: encoder.codingPath, debugDescription: "Path is not UTF-8"))
            }
            (name, value) = (.path, text)
        case .folderName(let text): (name, value) = (.folderName, text)
        case .fileExtension(let text): (name, value) = (.fileExtension, text)
        case .pattern(let text): (name, value) = (.pattern, text)
        }
        try values.encode(name, forKey: .type)
        try values.encode(value, forKey: .value)
    }
}

/// A named set of rules that several presets can share.
public struct RuleProfile: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var rules: [Rule]

    public init(id: String = UUID().uuidString, name: String, rules: [Rule]) {
        self.id = id
        self.name = name
        self.rules = rules
    }
}
