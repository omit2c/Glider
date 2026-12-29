import Foundation
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(2))) struct SavedSettingsTests {
    private let home = URL(filePath: "/Users/somebody")

    private func preset(_ paths: String...) -> Preset {
        let sources = paths.enumerated().map {
            Preset.Source(folderName: "S\($0)", folder: FolderReference(bookmark: Data("secret".utf8), lastKnownPath: $1))
        }
        return Preset(name: "Test", sources: sources, destination: FolderReference(bookmark: Data("x".utf8), lastKnownPath: "/Volumes/nas"), strategy: .mirror)
    }

    @Test func foldersAreNamedWithoutTheUser() throws {
        let preset = preset("/Users/somebody/Documents/ä", "/Users/somebody", "/Volumes/Photos/2026", "/Users/somebody else/x", "/opt/data")
        let settings = SavedSettings(preset, profiles: [], backupSet: UUID(), home: home)
        #expect((0..<5).map { settings.path(ofSource: "S\($0)") } == ["~/Documents/ä", "~", "/Volumes/Photos/2026", nil, nil])
        let text = try String(decoding: JSONEncoder().encode(settings), as: UTF8.self)
        #expect(!text.contains("somebody") && !text.contains("nas") && !text.contains(Data("secret".utf8).base64EncodedString()))
    }

    @Test func aFolderIsOnlyProposedIfItIsThere() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appending(path: "Documents"), withIntermediateDirectories: true)
        try Data().write(to: home.appending(path: "file"))
        let paths = ["Documents", "file", "gone", "../x"].map { home.path + "/" + $0 }
        let settings = SavedSettings(preset(paths[0], paths[1], paths[2], paths[3]), profiles: [], backupSet: UUID(), home: home)
        #expect((0..<4).map { settings.folder(ofSource: "S\($0)", home: home)?.lastPathComponent } == ["Documents", nil, nil, nil])
    }

    @Test func theFileIsWrittenOnlyWhenSomethingHasChanged() async throws {
        let backup = try BackupFixture(.versioned), location = { try backup.location() }
        try backup.write("a", to: "a")
        #expect(await backup.run().status == .complete)
        let file = backup.set.appending(path: ".glider/preset.json")
        func number() throws -> Int { try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as! Int }
        let first = try number()
        _ = await backup.run()
        #expect(try number() == first)
        backup.saved.retention.days = 7
        _ = await backup.run()
        #expect(try number() != first)
        #expect(try location().savedSettings()?.preset.retention.days == 7)

        // Damaged, of another backup, or from a newer version.
        try Data("{".utf8).write(to: file)
        #expect(try location().savedSettings() == nil)
        _ = await backup.run()
        #expect(try location().savedSettings() != nil)
        let text = try String(contentsOf: file, encoding: .utf8)
        try text.replacing(try #require(backup.saved.backupSetID).uuidString, with: UUID().uuidString).write(to: file, atomically: true, encoding: .utf8)
        #expect(try location().savedSettings() == nil)
        let newer = Data(#"{"format": 1000, "something": 1}"#.utf8)
        try newer.write(to: file)
        #expect(try location().savedSettings() == nil)
        #expect(await backup.run().status == .complete)
        #expect(try Data(contentsOf: file) == newer)
    }
}
