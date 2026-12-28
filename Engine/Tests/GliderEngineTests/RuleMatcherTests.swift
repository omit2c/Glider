import Foundation
import Testing
@testable import GliderEngine

@Suite struct RuleMatcherTests {
    private func matcher(_ kinds: Rule.Kind..., exceptions: [String] = []) throws -> RuleMatcher {
        RuleMatcher(rules: kinds.map { Rule(kind: $0) }, exceptions: try exceptions.map { try RelativePath($0) })
    }

    private func decide(_ matcher: RuleMatcher, _ path: String, folder: Bool = false) throws -> RuleDecision {
        matcher.decision(for: try RelativePath(path), isFolder: folder)
    }

    @Test func includesEverythingWithoutRules() throws {
        #expect(try decide(matcher(), "Documents/a") == .include)
    }

    @Test func ignoresDisabledRules() throws {
        let rule = Rule(isEnabled: false, kind: .folderName("dist"))
        #expect(try decide(RuleMatcher(rules: [rule], exceptions: []), "Documents/dist", folder: true) == .include)
    }

    @Test func excludesSelectedPathAndContents() throws {
        let matcher = try matcher(.path(RelativePath("Documents/Old")))
        #expect(try decide(matcher, "Documents/Old", folder: true) == .exclude)
        #expect(try decide(matcher, "Documents/Old/a/b") == .exclude)
        #expect(try decide(matcher, "Documents/Older") == .include)
        #expect(try decide(matcher, "Other/Documents/Old", folder: true) == .include)
    }

    @Test func excludesFolderNameAtAnyLevelButNotFiles() throws {
        let matcher = try matcher(.folderName("node_modules"))
        #expect(try decide(matcher, "Documents/a/b/node_modules", folder: true) == .exclude)
        #expect(try decide(matcher, "Documents/node_modules/x/y") == .exclude)
        #expect(try decide(matcher, "Documents/node_modules") == .include)
        #expect(try decide(matcher, "Documents/Node_Modules", folder: true) == .include)
    }

    @Test func neverExcludesTheSourceItself() throws {
        let matcher = try matcher(.folderName("dist"), .pattern("*"))
        #expect(try decide(matcher, "dist", folder: true) == .include)
        #expect(try decide(matcher, "dist/a") == .exclude)
    }

    @Test func comparesExtensionsWithoutAsciiCase() throws {
        let matcher = try matcher(.fileExtension(".Tmp"))
        #expect(try decide(matcher, "Documents/a.tmp") == .exclude)
        #expect(try decide(matcher, "Documents/a.b.TMP") == .exclude)
        #expect(try decide(matcher, "Documents/tmp") == .include)
        #expect(try decide(matcher, "Documents/.tmp") == .include)
        #expect(try decide(matcher, "Documents/a.tmpx") == .include)
    }

    @Test(arguments: [
        ("*.log", "S/a/b.log", true), ("*.log", "S/a/b.logs", false), ("*.log", "S/a.log/b", true),
        ("a?c", "S/abc", true), ("a?c", "S/ac", false), ("a?c", "S/a\u{E9}c", true), ("?", "S/\u{E9}", true),
        ("*a*b*c", "S/xxaxxbxxc", true), ("*a*b*c", "S/xxaxxcxxb", false), ("~$*", "S/~$Quote.docx", true),
        ("S/*/c", "S/a/c", true), ("S/*/c", "S/a/b/c", false), ("*/c", "S/a/c", false),
        ("S/**/c", "S/c", true), ("S/**/c", "S/a/b/c", true), ("**/a/*.o", "S/x/a/y.o", true),
        ("**/a/**/b/**/c", "S/a/a/b/x/c", true), ("**/a/**/b", "S/b/a", false), ("S/a/**", "S/a/x", true),
    ])
    func matchesPatterns(_ pattern: String, _ path: String, _ excluded: Bool) throws {
        #expect(try decide(matcher(.pattern(pattern)), path) == (excluded ? .exclude : .include))
    }

    @Test(arguments: [
        Rule.Kind.folderName(""), .folderName("a/b"), .fileExtension(""), .fileExtension("tar.gz"),
        .pattern(""), .pattern("/a"), .pattern("a//b"),
    ])
    func malformedRulesMatchNothing(_ kind: Rule.Kind) throws {
        #expect(!Rule(kind: kind).isValid)
        #expect(try decide(matcher(kind), "S/a") == .include)
        #expect(try decide(matcher(kind), "S/a.", folder: true) == .include)
    }

    @Test func entersExcludedFoldersOnlyAlongThePathToAnException() throws {
        let matcher = try matcher(.folderName("node_modules"), exceptions: ["S/node_modules/@me/lib"])
        #expect(try decide(matcher, "S/node_modules", folder: true) == .descendOnly)
        #expect(try decide(matcher, "S/node_modules/readme") == .exclude)
        #expect(try decide(matcher, "S/node_modules/other", folder: true) == .exclude)
        #expect(try decide(matcher, "S/node_modules/@me", folder: true) == .descendOnly)
        #expect(try decide(matcher, "S/node_modules/@me/lib", folder: true) == .include)
        #expect(try decide(matcher, "S/node_modules/@me/lib/node_modules/x") == .include)
        #expect(try decide(matcher, "S/node_modules/@me/library", folder: true) == .exclude)
        #expect(try decide(matcher, "S/a/node_modules", folder: true) == .exclude)
    }

    /// A missed exclusion backs up too much. A missed exception would silently back up too little.
    @Test func exclusionsAreStrictAndExceptionsLenientAboutSpelling() throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        #expect(try decide(matcher(.folderName(composed)), "S/\(decomposed)", folder: true) == .include)
        #expect(try decide(matcher(.folderName(decomposed)), "S/\(decomposed)", folder: true) == .exclude)
        let matcher = try matcher(.folderName("dist"), exceptions: ["S/dist/\(composed)"])
        #expect(try decide(matcher, "S/dist/\(decomposed)") == .include)
        #expect(try decide(matcher, "S/dist/Cafe\u{301}") == .include)
    }

    @Test func survivesStoringAsJSON() throws {
        let rules = [
            Rule(kind: .path(try RelativePath("S/cafe\u{301}\n"))), Rule(isEnabled: false, kind: .folderName("dist")),
            Rule(kind: .fileExtension("tmp")), Rule(kind: .pattern("**/*.o")),
        ]
        let profile = RuleProfile(name: "Mine", rules: rules)
        let copy = try JSONDecoder().decode(RuleProfile.self, from: JSONEncoder().encode(profile))
        #expect(copy == profile)
        guard case .path(let path) = copy.rules[0].kind else { Issue.record("wrong kind"); return }
        #expect(try path == RelativePath("S/cafe\u{301}\n"))
    }

    @Test func refusesUnsafeStoredPaths() {
        let json = Data(#"{"type":"path","value":"../x"}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Rule.Kind.self, from: json) }
    }

    @Test func builtInProfilesAreValidUniqueAndOff() {
        let rules = RuleProfile.builtIn.flatMap(\.rules)
        #expect(RuleProfile.builtIn.count == 5)
        #expect(rules.allSatisfy { $0.isValid && !$0.isEnabled })
        #expect(Set(rules.map(\.id)).count == rules.count)
        for name in ["node_modules", "dist", "target", ".build", ".venv", "__pycache__"] {
            #expect(rules.contains { $0.kind == .folderName(name) })
        }
    }
}
