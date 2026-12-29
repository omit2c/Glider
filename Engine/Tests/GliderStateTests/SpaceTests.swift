import Foundation
@testable import GliderEngine
import Testing
@testable import GliderState

@Suite(.timeLimit(.minutes(1))) struct SpaceTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let terabyte: Int64 = 1_000_000_000_000, gigabyte: Int64 = 1_000_000_000

    /// One sample a day, with the free space in gigabytes.
    private func history(_ free: [Int64], every days: Double = 1) -> SpaceHistory {
        var history = SpaceHistory()
        for (index, free) in free.enumerated() {
            history.add(.init(free: free * gigabyte, total: terabyte), at: start + Double(index) * days * 86_400)
        }
        return history
    }

    private func warning(_ history: SpaceHistory) -> SpaceHistory.Warning? { history.warning(for: history.samples.last!) }

    @Test func steadyGrowthLeadsToAWarning() {
        // 10 GB a day, with 200 GB left.
        #expect(warning(history((0...20).map { 400 - $0 * 10 })) == .fullIn(days: 20))
        #expect(warning(history((0...20).map { 700 - $0 * 10 })) == nil)
        #expect(warning(history([400, 330, 260, 190, 120], every: 7)) == .fullIn(days: 12))
    }

    @Test func aShortTimeOrOneLargeFolderIsNoTrend() {
        #expect(warning(history((0...10).map { 300 - $0 * 10 })) == nil)
        #expect(warning(history([500, 400, 300], every: 10)) == nil)
        #expect(warning(history((0...20).map { $0 < 10 ? 500 : 100 })) == nil)
        // Freed again and again.
        #expect(warning(history((0...20).map { 200 + $0 * 5 })) == nil)
    }

    @Test func littleSpaceIsAWarningOfItsOwn() {
        #expect(warning(history([49])) == .almostFull)
        #expect(warning(history([51])) == nil)
        // A small drive has less to spare.
        #expect(!VolumeSpace(free: 2 * gigabyte, total: 32 * gigabyte).isAlmostFull)
        #expect(VolumeSpace(free: gigabyte, total: 32 * gigabyte).isAlmostFull)
    }

    @Test func onlyOneSampleADayAndNoneOfAnotherDrive() throws {
        var history = SpaceHistory(), calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        for hour in 0..<200 {
            history.add(.init(free: Int64(hour), total: 1_000), at: start + Double(hour) * 3_600, calendar: calendar)
        }
        #expect(history.samples.count == 9 && history.samples.last?.space.free == 199)
        history.add(.init(free: 5, total: 1_000), at: start + 90 * 86_400, calendar: calendar)
        #expect(history.samples.count == 1)

        var other = self.history((0...20).map { 400 - $0 * 10 })
        other.add(.init(free: 200 * gigabyte, total: 2 * terabyte), at: start + 21 * 86_400)
        #expect(warning(other) == nil)
        let copy = try JSONDecoder().decode(SpaceHistory.self, from: JSONEncoder().encode(other))
        #expect(copy == other)
    }

    /// The folder where a server was mounted would tell about the disk of this Mac.
    @Test func aDestinationThatIsAwayIsNotMeasured() async throws {
        let folder = FileManager.default.temporaryDirectory
        var preset = Preset(name: "P", sources: [], destination: try FolderReference(to: folder), strategy: .mirror)
        let space = try #require(await Destinations().space(preset))
        #expect(space.free > 0 && space.total > space.free)
        preset.destinationVolume = .network(share: "backup")
        #expect(await Destinations().space(preset) == nil)
    }

    @MainActor @Test func theLastMeasurementStaysForLater() async throws {
        let files = try AppFixture()
        try files.write("four", to: "a.txt")
        let app = files.app, model = try app.save(files.draft().result(besides: []))
        app.startBackup(model)
        await files.wait(model)
        #expect(model.space != nil && model.storage == nil)
        await app.loadStorage(of: model)
        #expect(model.storage?.current == .init(files: 1, bytes: 4) && model.storage?.earlier.count == 0)

        let again = AppModel(folder: files.root.appending(path: "support"))
        await again.load()
        #expect(again.presets[0].space != nil && again.presets[0].spaceHistory == model.spaceHistory)
    }
}
