import Foundation
import Testing
@testable import GliderEngine

@Suite struct TestFolderTests {
    let base: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    @Test func rejectsOtherNames() {
        #expect(throws: TestFolderError.wrongName) { try TestFolder(base) }
    }

    @Test func rejectsMissingFolder() {
        #expect(throws: TestFolderError.missing) { try TestFolder(base.appending(path: "Glider Test")) }
    }

    @Test func rejectsLinkNamedLikeTheTestFolder() throws {
        let other = base.appending(path: "Real Data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let link = base.appending(path: "Glider Test")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        #expect(throws: TestFolderError.wrongName) { try TestFolder(link) }
    }

    @Test func createsSeparateRunFolders() throws {
        let url = base.appending(path: "Glider Test", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let folder = try TestFolder(url)
        let first = try folder.makeRunFolder(prefix: "smb")
        let second = try folder.makeRunFolder(prefix: "smb")
        #expect(first != second)
        #expect(first.deletingLastPathComponent().path == folder.url.path)
    }
}
