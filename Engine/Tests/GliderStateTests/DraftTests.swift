import Foundation
import GliderEngine
import Testing
@testable import GliderState

@Suite @MainActor struct DraftTests {
    @Test func aDraftSaysWhatIsMissing() throws {
        let fixture = try AppFixture()
        var draft = PresetDraft()
        #expect(draft.issues == [.noName, .noSources, .noDestination])
        draft.preset.name = "  Work "
        try draft.addSource(fixture.source)
        try draft.setDestination(fixture.destination)
        #expect(draft.issues.isEmpty)
        #expect(draft.result(besides: []).name == "Work")
        try fixture.write("x", to: "sub/file")
        try draft.addSource(fixture.source.appending(path: "sub"))
        #expect(draft.issues == [.overlap("Documents", "sub")])
        draft.removeSource(draft.preset.sources[1].id)
        try draft.setDestination(fixture.source)
        #expect(draft.issues == [.destinationInSource("Documents")])
    }

    @Test func sourcesWithTheSameNameStayApart() throws {
        let fixture = try AppFixture(), other = fixture.root.appending(path: "other/Documents")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        var draft = try fixture.draft()
        try draft.addSource(other)
        #expect(draft.preset.sources.map(\.folderName) == ["Documents", "Documents 2"])
        #expect(draft.issues.isEmpty)
    }

    @Test func anotherPlaceOrStrategyStartsANewSet() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        let old = model.preset

        var draft = PresetDraft(old)
        draft.preset.name = "Renamed"
        draft.preset.retention.days = 30
        #expect(draft.consequences.isEmpty && draft.shortensRetention)
        #expect(draft.result(besides: [old]).backupSetID == old.backupSetID)

        draft = PresetDraft(old)
        draft.preset.strategy = .mirror
        #expect(draft.consequences == [.newStrategy] && !draft.shortensRetention)
        let mirror = draft.result(besides: [old])
        #expect(mirror.backupSetID == nil && mirror.destinationSubfolder?.hasPrefix("Glider Backups/Work 2") == true)
        try fixture.app.save(mirror)
        #expect(model.status == .neverRun && model.runs.isEmpty)
        await fixture.backUp(model)
        #expect(model.status == .complete && model.preset.backupSetID != old.backupSetID)
        #expect(FileManager.default.fileExists(atPath: fixture.destination.appending(path: "Glider Backups/Work/Current/Documents/a.txt").path))

        let elsewhere = fixture.root.appending(path: "disk")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        draft = PresetDraft(old)
        try draft.setDestination(elsewhere)
        #expect(draft.consequences == [.newDestination])
        #expect(draft.result(besides: [old]).destinationSubfolder == nil)
        try draft.setDestination(fixture.destination)
        #expect(draft.consequences.isEmpty)
    }

    @Test func twoPresetsNeverShareAFolder() throws {
        let fixture = try AppFixture(), first = try fixture.addPreset()
        let second = try fixture.draft().result(besides: [first.preset])
        #expect(second.destinationSubfolder != nil)
        #expect(second.problems.isEmpty)
    }

    @Test func excludingAnItemEndsItsException() {
        var preset = Preset(name: "P", sources: [], destination: .init(bookmark: Data(), lastKnownPath: "/x"), strategy: .mirror)
        preset.exceptions = [path("S/a"), path("S/b")]
        preset.exclude(path("S/a"))
        preset.exclude(path("S/a"))
        #expect(preset.exceptions == [path("S/b")])
        #expect(preset.rules.map(\.kind) == [.path(path("S/a"))])
    }
}
