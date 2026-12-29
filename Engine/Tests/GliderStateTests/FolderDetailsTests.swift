import Foundation
@testable import GliderEngine
import Testing
@testable import GliderState

@Suite(.timeLimit(.minutes(1))) @MainActor struct FolderDetailsTests {
    /// 60 files from a build and 4 others.
    private func recommended(_ fixture: AppFixture) async throws -> (model: PresetModel, details: FolderDetails) {
        for number in 0..<60 { try fixture.write("x", to: "GIT/app/Debug/\(number).o") }
        for number in 0..<4 { try fixture.write("x", to: "GIT/app/\(number).swift") }
        let model = try fixture.addPreset()
        fixture.app.change(model) { $0.suggestions.files = 50 }
        await fixture.backUp(model)
        // The build folder explains all of it, so it is recommended alone. Pretend that the scan had found its parent.
        model.found = [FolderSuggestion(path: path("Documents/GIT"), reasons: [.manyFiles], fileCount: 64, byteCount: 64)]
        return (model, FolderDetails(model.suggestions[0], of: model, in: fixture.app))
    }

    @Test func anExcludedGroupMakesTheRecommendationGoAway() async throws {
        let fixture = try AppFixture(), (model, details) = try await recommended(fixture)
        let profiles = fixture.app.profiles
        await details.load()
        #expect(details.failure == nil && !details.isReading && details.contents?.folder.size.files == 64)
        #expect(!model.suggestions.isEmpty)
        let group = try #require(details.contents?.groups.first), rule = try #require(group.ruleInside)
        await details.exclude(rule)
        #expect(model.preset.rules.map(\.kind) == [.pattern("Documents/GIT/**/Debug")] && fixture.app.profiles == profiles)
        #expect(details.contents?.folder.size.files == 4 && details.contents?.groups.isEmpty == true)
        #expect(model.suggestions.isEmpty)

        // A second time, the rule is turned on again instead of added.
        fixture.app.change(model) { $0.rules[0].isEnabled = false }
        await details.exclude(rule)
        #expect(model.preset.rules.count == 1 && model.preset.rules[0].isEnabled)

        await fixture.backUp(model)
        #expect(model.status == .complete && model.suggestions.isEmpty)
    }

    @Test func aSingleFolderCanBeExcluded() async throws {
        let fixture = try AppFixture(), (model, details) = try await recommended(fixture)
        await details.exclude(.path(path("Documents/GIT/app/Debug")))
        #expect(model.preset.rules.map(\.kind) == [.path(path("Documents/GIT/app/Debug"))])
        #expect(details.contents?.folder.size.files == 4)
    }

    @Test func aMissingFolderIsAnErrorAndKeepsTheRecommendation() async throws {
        let fixture = try AppFixture(), (model, details) = try await recommended(fixture)
        try fixture.remove("GIT")
        await details.load()
        #expect(details.failure != nil && details.contents == nil && model.suggestions.count == 1)
    }
}
