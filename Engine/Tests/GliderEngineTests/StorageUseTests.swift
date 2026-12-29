import Foundation
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(1))) struct StorageUseTests {
    private func sizes(_ folders: [StorageUse.Folder]?) -> [String: Int64] {
        (folders ?? []).reduce(into: [:]) { $0["\($1.path)"] = $1.totals.bytes }
    }

    @Test(arguments: Strategy.allCases) func foldersIncludeWhatIsBelowThem(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        for (name, size) in [("top", 1), ("a/one", 10), ("a/b/c/two", 100), ("d/three", 1_000), ("empty/x", 0)] {
            try backup.write(String(repeating: "x", count: size), to: name)
        }
        #expect(await backup.run().status == .complete)
        try backup.write(String(repeating: "y", count: 20), to: "a/one")
        try backup.remove("d/three")
        #expect(await backup.run().status == .complete)

        let catalog = try backup.catalog(), use = try await catalog.storageUse()
        // What was deleted stays with every strategy until somebody cleans up. The old version of a changed file does not.
        let old: Int64 = strategy == .versioned ? 10 : 0
        #expect(use.totals.current == .init(files: 4, bytes: 121) && use.totals.earlier.bytes == 1_000 + old)
        #expect(try await catalog.storageTotals() == use.totals)
        #expect(sizes(use.folders) == ["S": 1_121 + old])
        #expect(use.folders[0].folders?.map(\.path) == [path("S/d"), path("S/a"), path("S/empty")])
        let a = try #require(use.folders[0].folders?[1])
        #expect(a.totals.bytes == 120 + old && sizes(a.folders) == ["S/a/b": 100] && sizes(a.folders?[0].folders) == ["S/a/b/c": 100])
        #expect(a.folders?[0].folders?[0].folders == nil)

        #expect(use.files.prefix(3).map(\.path) == [path("S/d/three"), path("S/a/b/c/two"), path("S/a/one")])
        #expect(use.files[0].isDeleted && !use.files[1].isDeleted)
        #expect(use.files[2].bytes == 20 + old && use.files[2].versions == (strategy == .versioned ? 2 : 1))
        #expect(try await catalog.storageUse(files: 2).files.count == 2)

        guard strategy != .versioned else { return }
        // What was cleaned up is gone from the destination.
        _ = try await backup.cleanUp(.deletedFiles)
        #expect(try await catalog.storageTotals().earlier.count == 0)
    }

    @Test func anEmptyBackupTakesUpNothing() async throws {
        let backup = try BackupFixture(.mirror)
        #expect(await backup.run().status == .complete)
        let use = try await backup.catalog().storageUse()
        #expect(use.totals == .init() && use.folders.isEmpty && use.files.isEmpty)
    }
}
