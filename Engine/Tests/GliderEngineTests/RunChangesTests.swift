import Foundation
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(2))) struct RunChangesTests {
    private func names(_ changes: RunChanges) -> [RunChanges.Kind: [String]] { changes.entries.mapValues { $0.map { "\($0.path)" } } }

    @Test(arguments: Strategy.allCases) func aRunKnowsWhatItHasChanged(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        for name in ["same", "edited", "gone", "sub/a"] { try backup.write("old", to: name) }
        #expect(await backup.run().status == .complete)
        try backup.write("newer", to: "edited")
        try backup.write("text", to: "sub/b")
        try backup.remove("gone")
        #expect(await backup.run().status == .complete)
        try backup.write("back", to: "gone")
        #expect(await backup.run().status == .complete)
        #expect(await backup.run().status == .complete)

        let catalog = try backup.catalog()
        let first = try await catalog.changes(in: 1)
        #expect(names(first) == [.added: ["edited", "gone", "same", "sub", "sub/a"]])
        #expect(first.totals == [.added: .init(files: 4, folders: 1, bytes: 12)])
        // The folder has another date now, but that is nothing to tell.
        let second = try await catalog.changes(in: 2)
        #expect(names(second) == [.added: ["sub/b"], .changed: ["edited"], .deleted: ["gone"]])
        #expect(second.totals[.changed] == .init(files: 1, folders: 0, bytes: 5))
        // It was deleted before, so it is new and not changed.
        #expect(try await names(catalog.changes(in: 3)) == [.added: ["gone"]])
        #expect(try await names(catalog.changes(in: 4)) == [:])
    }

    @Test func removedVersionsStayInTheHistory() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["a", "b"] { try backup.write("old", to: name) }
        _ = await backup.run()
        try backup.remove("a")
        _ = await backup.run()
        #expect(try await backup.cleanUp(.deletedFiles).removed.files == 1)
        #expect(try await names(backup.catalog().changes(in: 1)) == [.added: ["a", "b"]])
        #expect(try await names(backup.catalog().changes(in: 2)) == [.deleted: ["a"]])
    }

    @Test func theListIsLimitedButNotTheTotal() async throws {
        let backup = try BackupFixture(.mirror)
        for number in 0..<20 { try backup.write("x", to: "\(number)") }
        _ = await backup.run()
        let changes = try await backup.catalog().changes(in: 1, limit: 5)
        #expect(changes.entries[.added]?.count == 5 && changes.totals[.added]?.files == 20)
    }

    /// After a lost connection, a run can replace what it has copied itself.
    @Test func aVersionThatLivedOnlyWithinTheRunDoesNotCount() async throws {
        let backup = try BackupFixture(.versioned)
        for name in ["old", "same"] { try backup.write("1", to: name) }
        _ = await backup.run()
        let catalog = try backup.catalog(), source = try await catalog.sources()[0].id, run = try await catalog.beginRun().id
        let sample = try #require(try await catalog.openEntries(of: source).first).version
        func version(_ name: String) -> Catalog.Version {
            var version = sample
            version.path = path(name)
            return version
        }
        try await catalog.record([
            .added(version("new")), .replaced(version("new"), previous: .versions(run)),
            .added(version("short")), .deleted(path("short"), to: .deleted(run)),
            .replaced(version("old"), previous: .versions(run)),
        ], source: source, run: run)
        try await catalog.finishRun(run, status: .complete)
        #expect(try await names(catalog.changes(in: run)) == [.added: ["new"], .changed: ["old"]])
    }
}
