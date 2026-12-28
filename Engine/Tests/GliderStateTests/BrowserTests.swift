import Foundation
import GliderEngine
import Testing
@testable import GliderState

@Suite(.timeLimit(.minutes(2))) @MainActor struct BrowserTests {
    /// The example of the design: A and B, then A changed and C added, then B deleted.
    private func threeStates() async throws -> (AppFixture, PresetModel, StateBrowser) {
        let fixture = try AppFixture()
        try fixture.write("A1", to: "docs/A")
        try fixture.write("B", to: "docs/B")
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        try fixture.write("A2 longer", to: "docs/A")
        try fixture.write("C", to: "docs/C")
        await fixture.backUp(model)
        try fixture.remove("docs/B")
        await fixture.backUp(model)
        let browser = StateBrowser(model, in: fixture.app)
        await browser.load(model)
        return (fixture, model, browser)
    }

    @Test func everyStateShowsItsFiles() async throws {
        let (fixture, _, browser) = try await threeStates()
        defer { withExtendedLifetime(fixture) {} }
        #expect(browser.states.count == 3 && browser.run?.id == browser.states[0].id)
        #expect(browser.items.map(\.name) == ["docs"])
        await browser.open(browser.items[0])
        #expect(browser.items.map(\.name) == ["A", "C"])
        #expect(browser.trail.map(\.name) == ["Documents", "docs"])
        await browser.show(browser.states[2])
        #expect(browser.items.map(\.name) == ["A", "B"])
        #expect(browser.items[0].entry.version.size == 2)
        await browser.goUp()
        #expect(browser.items.map(\.name) == ["docs"] && !browser.canGoUp)
    }

    @Test func aFolderThatDidNotExistYetOpensTheOneAbove() async throws {
        let (fixture, model, browser) = try await threeStates()
        try fixture.write("D", to: "docs/new/D")
        await fixture.backUp(model)
        await browser.load(model)
        await browser.show(browser.states[0])
        await browser.open(browser.items[0])
        await browser.open(browser.items.first { $0.name == "new" }!)
        #expect(browser.items.map(\.name) == ["D"])
        await browser.show(browser.states[3])
        #expect(browser.trail.map(\.name) == ["Documents", "docs"] && browser.items.map(\.name) == ["A", "B"])
    }

    @Test func searchFindsDeletedFilesAndVersions() async throws {
        let (fixture, _, browser) = try await threeStates()
        defer { withExtendedLifetime(fixture) {} }
        await browser.search("b")
        #expect(browser.results?.map(\.fullPath) == ["Documents/docs/B"])
        #expect(browser.results?[0].entry.endRun != nil)
        await browser.search("docs/a")
        await browser.loadVersions(of: browser.results?.first)
        #expect(browser.versions.map(\.entry.version.size) == [9, 2])
        await browser.search(" ")
        #expect(browser.results == nil)
    }

    @Test func aStateIsRestoredIntoANewFolder() async throws {
        let (fixture, model, browser) = try await threeStates()
        let restore = RestoreModel(.state(browser.states[1].id), name: "Tuesday", of: model, in: fixture.app)
        let folder = fixture.root.appending(path: "out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        restore.plan(newFolderIn: folder)
        await restore.finishPlanning()
        guard case .confirming(let plan) = restore.step else { Issue.record("\(restore.step)"); return }
        #expect(plan.total.files == 3 && plan.conflicts.isEmpty)
        restore.restore()
        await restore.finishPlanning()
        guard case .done(let report) = restore.step else { Issue.record("\(restore.step)"); return }
        #expect(report.restored.files == 3 && report.problems.isEmpty)
        let new = try #require(restore.newFolder)
        #expect(try String(contentsOf: new.appending(path: "Documents/docs/A"), encoding: .utf8) == "A2 longer")
        #expect(RestoreModel.freeName(new.lastPathComponent, in: folder) == new.lastPathComponent + " 2")
    }

    @Test func conflictsAtTheOriginalPlaceAreShown() async throws {
        let (fixture, model, browser) = try await threeStates()
        await browser.search("docs/a")
        await browser.loadVersions(of: browser.results?.first)
        let restore = RestoreModel(.version(browser.versions[1].id), name: "A", of: model, in: fixture.app)
        restore.planOriginal()
        await restore.finishPlanning()
        guard case .confirming(let plan) = restore.step else { Issue.record("\(restore.step)"); return }
        #expect(plan.conflicts.count == 1)
        restore.choices.others = .replace
        restore.restore()
        await restore.finishPlanning()
        #expect(try String(contentsOf: fixture.source.appending(path: "docs/A"), encoding: .utf8) == "A1")
    }
}
