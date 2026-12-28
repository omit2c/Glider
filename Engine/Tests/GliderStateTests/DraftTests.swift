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

@Suite struct EstimateTests {
    private func progress(_ files: Int, _ bytes: Int64, of filesTotal: Int?, _ bytesTotal: Int64?) -> RunProgress {
        RunProgress(phase: .copying, filesDone: files, bytesDone: bytes, filesTotal: filesTotal, bytesTotal: bytesTotal)
    }

    @Test func nothingIsSaidTooEarly() {
        var estimate = Estimate()
        let start = ContinuousClock.now
        for second in 0...20 { estimate.add(progress(second * 10, 0, of: 1_000, 0), at: start + .seconds(second)) }
        #expect(estimate.filesPerSecond == 10 && estimate.remaining == nil)
        for second in 21...40 { estimate.add(progress(second * 10, 0, of: 1_000, 0), at: start + .seconds(second)) }
        #expect(estimate.remaining == .seconds(60))
    }

    @Test func theSlowerPartDecides() {
        var estimate = Estimate()
        let start = ContinuousClock.now
        for second in 0...40 { estimate.add(progress(second * 10, Int64(second) * 1_000, of: 500, 1_040_000), at: start + .seconds(second)) }
        #expect(estimate.remaining == .seconds(1_000))
    }

    @Test func aPauseStartsOver() {
        var estimate = Estimate()
        let start = ContinuousClock.now
        for second in 0...40 { estimate.add(progress(second, 0, of: 100, 0), at: start + .seconds(second)) }
        var paused = progress(40, 0, of: 100, 0)
        paused.isPaused = true
        estimate.add(paused, at: start + .seconds(41))
        #expect(estimate.remaining == nil && estimate.filesPerSecond == nil)
    }
}
