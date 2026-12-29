import Foundation
import GliderEngine
import Testing
@testable import GliderState

@MainActor struct ActivityTests {
    private func entry(_ number: Int) throws -> Activity { try Activity(.copying(Int64(number)), RelativePath("S/\(number)")) }

    @Test func aViewGetsOnlyWhatIsNew() throws {
        let log = ActivityLog()
        log.add(try (0..<3).map(entry))
        let seen = log.count
        log.add(try (3..<5).map(entry))
        #expect(try Array(log.entries(since: seen)) == log.entries.suffix(2) && log.entries.last?.path == RelativePath("S/4"))
        #expect(log.entries(since: log.count).isEmpty)

        log.clear()
        #expect(log.entries.isEmpty && log.entries(since: seen).isEmpty)
        log.add(try [entry(5)])
        #expect(log.entries(since: seen).count == 1)
    }

    @Test func onlyTheNewestStepsStay() throws {
        let log = ActivityLog()
        log.add(try (0..<ActivityLog.limit + 5).map(entry))
        #expect(try log.entries.count == ActivityLog.limit && log.entries.first?.path == RelativePath("S/5"))
        #expect(log.entries(since: 0).count == ActivityLog.limit)
    }

    @Test func theLogOfABackupStaysAfterItsEnd() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        #expect(model.log == nil)
        fixture.app.startBackup(model)
        await fixture.wait(model)
        #expect(model.job == nil)
        let steps = try #require(model.log).entries
        #expect(steps.contains { $0.step == .phase(.scanning) } && steps.contains { $0.step == .placed(previous: nil) })
        // The check of a part of the copies belongs to the same job.
        let phases = steps.compactMap { if case .phase(let phase) = $0.step { phase } else { nil } }
        #expect(phases.suffix(3) == [.finishing, .preparing, .checking])
    }
}
