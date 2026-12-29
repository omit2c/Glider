import Foundation
@testable import GliderEngine
import Testing
@testable import GliderState

@Suite(.timeLimit(.minutes(1))) @MainActor struct StatisticsModelTests {
    @Test func statisticsAreReadAgainOnlyAfterAChange() async throws {
        let fixture = try AppFixture(), model = try fixture.addPreset()
        try await fixture.app.loadStatistics(of: model)
        #expect(model.statistics == nil)

        try fixture.write("one", to: "a.txt")
        await fixture.backUp(model)
        try await fixture.app.loadStatistics(of: model)
        #expect(model.statistics?.current.files == 1 && model.statistics?.largest?.owner == model.id)
        #expect(!model.hasOldStatistics)

        try fixture.write("two", to: "b.txt")
        await fixture.backUp(model)
        #expect(model.hasOldStatistics && model.statistics?.current.files == 1)
        try await fixture.app.loadStatistics(of: model)
        #expect(model.statistics?.current.files == 2 && model.statistics?.sizes.count == 2)
    }

    @Test func aMissingCatalogIsAnErrorEveryTime() async throws {
        let fixture = try AppFixture(), model = try fixture.addPreset()
        try fixture.write("one", to: "a.txt")
        await fixture.backUp(model)
        try FileManager.default.removeItem(at: fixture.app.files.catalogs)
        for _ in 0..<2 {
            await #expect(throws: (any Error).self) { try await fixture.app.loadStatistics(of: model) }
        }
    }
}
