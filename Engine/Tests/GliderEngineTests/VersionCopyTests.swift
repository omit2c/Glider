import Foundation
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(2))) struct VersionCopyTests {
    private func backup() async throws -> (BackupFixture, [Catalog.Entry], URL) {
        let backup = try BackupFixture(.versioned), modified = Date(timeIntervalSince1970: 1_700_000_000)
        try backup.write("first", to: "sub/Bäcker.txt", modified: modified)
        #expect(await backup.run().status == .complete)
        try backup.write("second version", to: "sub/Bäcker.txt")
        #expect(await backup.run().status == .complete)
        let folder = backup.root.appending(path: "look")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let versions = try await backup.catalog().copies().sorted { $0.firstRun > $1.firstRun }
        #expect(versions.count == 2)
        return (backup, versions, folder)
    }

    private func names(in folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

    @Test func anyVersionCanBeLookedAt() async throws {
        let (backup, versions, folder) = try await backup()
        let before = try backup.contents(of: backup.set)
        for (entry, text) in zip(versions, ["second version", "first"]) {
            let file = try await VersionCopy(try backup.location()).write(entry, into: folder)
            #expect(file.lastPathComponent == "Bäcker.txt")
            #expect(try String(contentsOf: file, encoding: .utf8) == text)
            #expect(!FileManager.default.isWritableFile(atPath: file.path))
            if text == "first" {
                #expect(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == Date(timeIntervalSince1970: 1_700_000_000))
            }
            try FileManager.default.removeItem(at: file)
        }
        #expect(try backup.contents(of: backup.set) == before)
    }

    @Test func aDamagedCopyIsNotShown() async throws {
        let (backup, versions, folder) = try await backup()
        try Data("sec0nd version".utf8).write(to: backup.set.appending(path: "Current/S/sub/Bäcker.txt"))
        await #expect(throws: RestoreProblem.damaged) { try await VersionCopy(try backup.location()).write(versions[0], into: folder) }
        #expect(try names(in: folder).isEmpty)
    }

    @Test func aCanceledCopyLeavesNothing() async throws {
        let (backup, versions, folder) = try await backup()
        let location = try backup.location()
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await VersionCopy(location).write(versions[0], into: folder)
        }
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(try names(in: folder).isEmpty)
    }
}
