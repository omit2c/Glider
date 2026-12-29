import Foundation

public enum RuleDecision: Sendable {
    case include
    /// Leave out the item and everything below it.
    case exclude
    /// The folder is excluded, but an exception lies somewhere below it. Nothing else in it is included.
    case descendOnly
}

/// A fixed copy of the enabled rules, prepared for many lookups.
///
/// Paths start with the name of their source. The source itself is never excluded.
///
/// What rules match:
/// - A path matches that item. A folder name matches folders only, never files or links.
/// - An extension is the text after the last dot of a file or folder name. `.tmp` has no extension.
/// - A pattern without `/` matches a file or folder name at any level. A pattern with `/` matches a
///   whole path, starting with the source name. `*` stands for any text and `?` for one Unicode
///   scalar, both within one name. A component `**` stands for any number of components, also none.
///   There is no escape character and no other special syntax.
/// - Whatever lies below an excluded folder is excluded too.
/// - Exceptions win over every rule, for the item and everything below it.
///
/// Spelling: rules compare bytes, including letter case and Unicode form. A rule that misses a
/// differently spelled name backs up too much, which the user can see. Two cases are looser:
/// - ASCII letter case in extensions, because programs write both `.TMP` and `.tmp`.
/// - Letter case and Unicode form in exceptions, because a missed exception would silently leave
///   out data the user asked for. The usual macOS file systems treat such spellings as one file.
public struct RuleMatcher: Sendable {
    private var paths: Set<RelativePath> = []
    private var folderNames: Set<ArraySlice<UInt8>> = []
    private var extensions: Set<[UInt8]> = []
    private var namePatterns: [[UInt8]] = []
    private var pathPatterns: [Wildcard] = []
    private let exceptions: [RelativePath]

    public init(rules: [Rule], exceptions: [RelativePath]) {
        self.exceptions = exceptions.map(\.looselySpelled)
        for rule in rules where rule.isEnabled && rule.isValid {
            switch rule.kind {
            case .path(let path): paths.insert(path)
            case .folderName(let name): folderNames.insert(Array(name.utf8)[...])
            case .fileExtension(let text): extensions.insert(Self.lowercased(Rule.bareExtension(text).utf8))
            case .pattern(let text):
                let pattern = Wildcard(text)
                if let name = pattern.nameOnly { namePatterns.append(name) } else { pathPatterns.append(pattern) }
            }
        }
    }

    /// Answers for any path, also one that no longer exists.
    public func decision(for path: RelativePath, isFolder: Bool) -> RuleDecision {
        guard let parent = path.parent else { return .include }
        return decision(for: path, isFolder: isFolder, parent: decision(for: parent, isFolder: true))
    }

    /// No rule can leave it out, because it lies in an exception.
    func alwaysIncludes(_ path: RelativePath) -> Bool {
        guard !exceptions.isEmpty else { return false }
        return exceptions.contains(where: path.looselySpelled.isInside)
    }

    /// Faster when walking down a tree, where the answer for the parent is already known.
    func decision(for path: RelativePath, isFolder: Bool, parent: RuleDecision) -> RuleDecision {
        if parent == .exclude { return .exclude }
        guard parent == .descendOnly || matchesRule(path, isFolder: isFolder) else { return .include }
        guard !exceptions.isEmpty else { return .exclude }
        let loose = path.looselySpelled
        if exceptions.contains(where: loose.isInside) { return .include }
        return isFolder && exceptions.contains { $0.isInside(loose) } ? .descendOnly : .exclude
    }

    private func matchesRule(_ path: RelativePath, isFolder: Bool) -> Bool {
        let nameStart = path.bytes.lastIndex(of: RelativePath.slash).map { $0 + 1 } ?? 0
        let name = path.bytes[nameStart...]
        if isFolder, folderNames.contains(name) { return true }
        if !extensions.isEmpty, let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > nameStart,
           extensions.contains(Self.lowercased(name[(dot + 1)...])) { return true }
        return namePatterns.contains { Wildcard.matches($0, name) }
            || paths.contains(path)
            || pathPatterns.contains { $0.matches(path) }
    }

    private static func lowercased(_ bytes: some Sequence<UInt8>) -> [UInt8] {
        bytes.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 + 32 : $0 }
    }
}

extension RelativePath {
    /// The same result for all spellings that a case-insensitive file system treats as one name.
    var looselySpelled: RelativePath {
        guard let text = String(validating: bytes, as: UTF8.self) else { return self }
        return (try? RelativePath(looseSpelling(text))) ?? self
    }
}

func looseSpelling(_ text: String) -> String {
    text.lowercased().precomposedStringWithCanonicalMapping
}
