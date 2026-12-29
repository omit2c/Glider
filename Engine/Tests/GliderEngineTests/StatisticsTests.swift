import Foundation
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(1))) struct StatisticsTests {
    private func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }
    private let berlin = TimeZone(identifier: "Europe/Berlin")!

    @Test(arguments: Strategy.allCases) func theSizeFollowsEveryBackup(_ strategy: Strategy) async throws {
        let backup = try BackupFixture(strategy)
        try backup.write("12345", to: "a.txt")
        try backup.write("123", to: "b.txt")
        #expect(await backup.run().status == .complete)
        try backup.write("1234567890", to: "a.txt")
        #expect(await backup.run().status == .complete)
        try backup.remove("b.txt")
        #expect(await backup.run().status == .complete)

        let result = try await backup.catalog().statistics()
        #expect(result.sizes.map(\.total) == [.init(files: 2, bytes: 8), .init(files: 2, bytes: 13), .init(files: 1, bytes: 10)])
        #expect(result.backups.map(\.copied) == [.init(files: 2, bytes: 8), .init(files: 1, bytes: 10), .init()])
        #expect(result.current == .init(files: 1, bytes: 10))
        #expect(result.mostChanged.map(\.path) == [path("S/a.txt")] && result.mostChanged[0].versions == 2 && result.mostChanged[0].bytes == 10)
        // Every strategy keeps what was deleted until somebody cleans up.
        #expect(result.onlyInBackup == .init(files: 1, bytes: 3))
        guard strategy != .versioned else { return }
        _ = try await backup.cleanUp(.deletedFiles)
        #expect(try await backup.catalog().statistics().onlyInBackup == .init())
        #expect(try await backup.catalog().statistics().backups.count == 3)
    }

    @Test func aRenamedFileIsNotOnlyInTheBackup() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("contents", to: "old name")
        try backup.write("gone", to: "gone")
        #expect(await backup.run().status == .complete)
        try backup.rename("old name", to: "new name")
        try backup.remove("gone")
        #expect(await backup.run(approval: Approval(affected: 100)).status == .complete)
        #expect(try await backup.catalog().statistics().onlyInBackup == .init(files: 1, bytes: 4))
    }

    @Test func datesCountInLocalTimeAndOnlyIfTheyAreReal() async throws {
        let backup = try BackupFixture(.versioned)
        // New Year's Eve in London is already 2020 in Berlin, a Wednesday.
        try backup.write("a", to: "a", modified: date("2019-12-31T23:10:00Z"))
        try backup.write("bb", to: "b", modified: date("2019-12-31T23:50:00Z"))
        try backup.write("c", to: "c", modified: date("1998-06-05T12:00:00Z"))
        for (name, text) in [("epoch", "1970-01-01T00:00:00Z"), ("dos", "1980-01-01T00:00:00Z"), ("npm", "1985-10-26T08:15:00Z"), ("future", "2090-01-01T00:00:00Z")] {
            try backup.write("x", to: name, modified: date(text))
        }
        #expect(await backup.run().status == .complete)

        let result = try await backup.catalog().statistics(timeZone: berlin)
        #expect(result.years == [2020: .init(files: 2, bytes: 3), 1998: .init(files: 1, bytes: 1)])
        #expect(result.current.files == 7 && result.oldest?.path == path("S/c"))
        // Two files in the same hour count once.
        #expect(result.rhythm[3][0] == 1 && result.rhythm[5][14] == 1 && result.rhythm.joined().reduce(0, +) == 2)
    }

    @Test func contentsTellFilesApart() async throws {
        let backup = try BackupFixture(.mirror)
        for name in ["one.jpg", "two.JPG", "deep/three.jpg"] { try backup.write("same", to: name) }
        for name in ["empty 1", "empty 2"] { try backup.write("", to: name) }
        try backup.write("a much larger file", to: "The one with the longest name of all.ts")
        #expect(await backup.run().status == .complete)

        let result = try await backup.catalog().statistics()
        #expect(result.duplicates == .init(files: 2, bytes: 8))
        #expect(result.kinds == [.pictures: .init(files: 3, bytes: 12), .code: .init(files: 1, bytes: 18), .other: .init(files: 2)])
        #expect(result.largest?.path == path("S/The one with the longest name of all.ts") && result.longestName == result.largest)
        #expect(result.mostChanged.isEmpty)
    }

    @Test func anEmptyBackupHasNothingToTell() async throws {
        let backup = try BackupFixture(.versioned)
        #expect(await backup.run().status == .complete)
        let result = try await backup.catalog().statistics()
        #expect(result.backups.count == 1 && result.sizes.isEmpty && result.current == .init() && result.largest == nil)
    }

    @Test func severalBackupsAddUp() {
        func size(_ day: Double, _ files: Int) -> BackupStatistics.Size {
            .init(date: Date(timeIntervalSince1970: day * 86_400), total: .init(files: files, bytes: Int64(files) * 10))
        }
        func item(_ name: String, versions: Int) -> BackupStatistics.Item {
            .init(path: path(name), bytes: Int64(versions), modifiedAt: Date(timeIntervalSince1970: Double(versions)), versions: versions)
        }
        var one = BackupStatistics(), other = BackupStatistics()
        (one.sizes, other.sizes) = ([size(1, 5), size(3, 6)], [size(2, 100), size(4, 90)])
        (one.activeHours, other.activeHours) = ([1, 2], [2, 3])
        (one.years, other.years) = ([2020: .init(files: 1)], [2020: .init(files: 2), 2021: .init(files: 3)])
        (one.mostChanged, other.mostChanged) = ([9, 7, 5].map { item("a", versions: $0) }, [8, 6, 4].map { item("b", versions: $0) })
        (one.oldest, other.largest) = (item("a", versions: 1), item("b", versions: 2))

        let owner = UUID(), sum = one.owned(by: owner) + other
        #expect(sum.sizes.map(\.total.files) == [5, 105, 106, 96])
        #expect(sum.activeHours == [1, 2, 3] && sum.years == [2020: .init(files: 3), 2021: .init(files: 3)])
        #expect(sum.mostChanged.map(\.versions) == [9, 8, 7, 6, 5] && sum.mostChanged.map(\.owner) == [owner, nil, owner, nil, owner])
        #expect(sum.oldest?.owner == owner && sum.largest?.path == path("b"))
    }

    @Test func extensionsTellTheKind() {
        #expect(FileCategory.fileExtension(of: Array(".zshrc".utf8)).isEmpty)
        #expect(FileCategory(fileExtension: "HEIC") == .pictures && FileCategory(fileExtension: "mov") == .videos)
        #expect(FileCategory(fileExtension: "pdf") == .documents && FileCategory(fileExtension: "zip") == .archives)
        #expect(FileCategory(fileExtension: "swift") == .code && FileCategory(fileExtension: "") == .other)
    }
}
