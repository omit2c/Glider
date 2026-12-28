/// A pattern as described at `RuleMatcher`.
struct Wildcard: Sendable {
    private enum Part: Sendable {
        case anyFolders
        case name([UInt8])
    }

    private let parts: [Part]

    init(_ pattern: String) {
        let names = pattern.split(separator: "/")
        parts = (names.count == 1 ? [.anyFolders] : []) + names.map { $0 == "**" ? .anyFolders : .name(Array($0.utf8)) }
    }

    /// A pattern without a slash only concerns the name, which is much cheaper to compare.
    var nameOnly: [UInt8]? {
        guard parts.count == 2, case .anyFolders = parts[0], case .name(let name) = parts[1] else { return nil }
        return name
    }

    func matches(_ path: RelativePath) -> Bool {
        let names = path.components
        return Self.match(
            parts.count, names.count,
            isStar: { if case .anyFolders = parts[$0] { true } else { false } },
            consume: { part, name in
                if case .name(let pattern) = parts[part], Self.matches(pattern, names[name]) { 1 } else { nil }
            }
        )
    }

    static func matches(_ pattern: [UInt8], _ name: ArraySlice<UInt8>) -> Bool {
        let start = name.startIndex
        return match(
            pattern.count, name.count,
            isStar: { pattern[$0] == UInt8(ascii: "*") },
            consume: { at, offset in
                let byte = name[start + offset]
                guard pattern[at] == UInt8(ascii: "?") else { return pattern[at] == byte ? 1 : nil }
                guard !UTF8.isContinuation(byte) else { return nil }
                return 1 + name[(start + offset + 1)...].prefix(while: UTF8.isContinuation).count
            }
        )
    }

    /// Going back only to the latest star is enough and keeps the time bounded by pattern times text.
    /// `consume` returns how much text the pattern element covers, or nil.
    private static func match(
        _ patternCount: Int, _ textCount: Int, isStar: (Int) -> Bool, consume: (Int, Int) -> Int?
    ) -> Bool {
        var at = 0, text = 0
        var star: (at: Int, text: Int)?
        while text < textCount {
            if at < patternCount, isStar(at) {
                star = (at, text)
                at += 1
            } else if at < patternCount, let count = consume(at, text) {
                at += 1
                text += count
            } else if let last = star {
                star = (last.at, last.text + 1)
                at = last.at + 1
                text = last.text + 1
            } else {
                return false
            }
        }
        while at < patternCount, isStar(at) { at += 1 }
        return at == patternCount
    }
}
