import Foundation
import Testing
@testable import GliderEngine

@Suite struct RelativePathTests {
    @Test(arguments: ["/a", "a/", "a//b", "../a", "a/..", "./a", "a/./b", "a\0b"])
    func rejectsUnsafePaths(_ path: String) {
        #expect(throws: PathError.invalidComponent) { try RelativePath(path) }
    }

    @Test func rejectsEmptyPath() {
        #expect(throws: PathError.empty) { try RelativePath("") }
    }

    @Test func keepsUnicodeSpellingsApart() throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        #expect(composed == decomposed)
        #expect(try RelativePath(composed) != RelativePath(decomposed))
    }

    @Test func knowsTheFormThatTheSystemSends() throws {
        let forms = [
            ("plain", "plain"), ("caf\u{E9}", "cafe\u{301}"), ("cafe\u{301}", "cafe\u{301}"),
            ("\u{D55C}", "\u{1112}\u{1161}\u{11AB}"), ("\u{304C}", "\u{304B}\u{3099}"),
            // Unlike in plain NFD, these stay as they are.
            ("\u{212B}", "\u{212B}"), ("\u{2126}", "\u{2126}"), ("\u{2241}", "\u{2241}"), ("\u{F900}", "\u{F900}"),
        ]
        for (name, form) in forms {
            #expect(try Array(RelativePath("a/\(name)/b").inSystemForm.bytes) == Array("a/\(form)/b".utf8), "\(name)")
        }
        let invalid = try RelativePath(validating: [0x61, 0xFF, 0x2F, 0xC3, 0xA9])
        #expect(invalid.inSystemForm == invalid)
    }

    @Test func acceptsNamesThatOnlyLookSpecial() throws {
        #expect(try RelativePath("...").components.count == 1)
        #expect(try RelativePath("a/.git/b..c").components.count == 3)
        #expect(try RelativePath(validating: [0xFF, 0xFE]).bytes == [0xFF, 0xFE])
    }

    @Test func knowsParentAndContainment() throws {
        let path = try RelativePath("a/b/c")
        #expect(try path.parent == RelativePath("a/b"))
        #expect(try RelativePath("a").parent == nil)
        #expect(try path.isInside(RelativePath("a/b")))
        #expect(try path.isInside(path))
        #expect(try !RelativePath("ab").isInside(RelativePath("a")))
    }

    @Test func appendRejectsSeparators() throws {
        let path = try RelativePath("a")
        #expect(try path.appending(Array("b".utf8)) == RelativePath("a/b"))
        #expect(throws: PathError.invalidComponent) { try path.appending(Array("b/c".utf8)) }
        #expect(throws: PathError.invalidComponent) { try path.appending(Array("..".utf8)) }
    }

    @Test func survivesCodingByteForByte() throws {
        let paths = try [Array("a/e\u{301}".utf8), Array("a/\u{E9}".utf8), [0x61, 0xFF, 0x2F, 0x62]].map { try RelativePath(validating: $0) }
        #expect(try JSONDecoder().decode([RelativePath].self, from: JSONEncoder().encode(paths)) == paths)
        #expect(throws: (any Error).self) { try JSONDecoder().decode([RelativePath].self, from: Data(#"["../up"]"#.utf8)) }
    }
}
