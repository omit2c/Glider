import Foundation
import GliderEngine
import Testing
@testable import SMBProbe

@Suite struct SMBProbeTests {
    @Test func summaryInterpolatesAndIgnoresOrder() throws {
        let summary = try #require(Summary([4, 1, 3, 2]))
        #expect(summary.median == 2.5)
        #expect(summary.low == 1 && summary.high == 4)
        #expect(abs(summary.p95 - 3.85) < 1e-9)
        #expect(Summary([7])?.p95 == 7)
        #expect(Summary([]) == nil)
    }

    @Test func speedupComparesWithinTheSameRound() {
        // The connection halved in round 2. Compared per round, the gain is still 4 both times.
        #expect(speedups([40, 20, 99], over: [10, 5, nil]) == [4, 4])
        #expect(speedups([40, nil], over: [10, 5]) == [4])
    }

    @Test func optionsParse() throws {
        let options = try Options(["--checks", "small,journal", "--modes", "staged-fsync", "--workers", "1,8", "--seconds", "3"])
        #expect(options.checks == [.small, .journal])
        #expect(options.modes == [.stagedFsync])
        #expect(options.workers == [1, 8])
        #expect(options.seconds == 3)
        #expect(options.rounds == Options().rounds)
        #expect(try Options(["--layouts", "per-worker,mixed"]).layouts == [.perWorker, .mixed])
        #expect(throws: OptionError.invalidValue("--orders", "999")) { try Options(["--orders", "0,999"]) }
        #expect(throws: OptionError.unknown("--fast")) { try Options(["--fast", "1"]) }
        #expect(throws: OptionError.missingValue("--rounds")) { try Options(["--rounds"]) }
        #expect(throws: OptionError.invalidValue("--workers", "0")) { try Options(["--workers", "4,0"]) }
        #expect(throws: OptionError.invalidValue("--checks", "")) { try Options(["--checks", "small,"]) }
    }

    @Test func fileSizesStayInRangeAndRepeat() {
        let sizes = (0..<2000).map(SmallFiles.size)
        #expect(sizes.allSatisfy { (4096...32768).contains($0) })
        #expect(sizes == (0..<2000).map(SmallFiles.size))
        #expect(Set(sizes).count > 1000)
    }

    @Test func cleanupRemovesOnlyItsOwnFolder() throws {
        let (parent, folder) = try temporaryTestFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let neighbor = folder.url.appending(path: "smb-probe-of-someone-else")
        try FileManager.default.createDirectory(at: neighbor, withIntermediateDirectories: false)
        let kept = neighbor.appending(path: "keep.txt")
        try Data("keep".utf8).write(to: kept)

        let run = try RunFolder(in: folder)
        try FileManager.default.createDirectory(atPath: run.path + "/a/b/c", withIntermediateDirectories: true)
        for index in 0..<40 { try Data().write(to: URL(fileURLWithPath: "\(run.path)/a/b/\(index)")) }
        // A link that leads outside must disappear without touching what it points to.
        try FileManager.default.createSymbolicLink(atPath: run.path + "/a/out", withDestinationPath: neighbor.path)

        let result = run.remove()
        #expect(result.deleted == 41)
        #expect(result.problems.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: run.path))
        #expect(try Data(contentsOf: kept) == Data("keep".utf8))
    }

    @Test func smallRunCompletesAndLeavesNothingBehind() async throws {
        let (parent, folder) = try temporaryTestFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let lines = Shared<[String]>([])
        try await SMBProbe.run(
            in: folder,
            arguments: ["--workers", "1,2", "--rounds", "1", "--seconds", "1", "--files", "5", "--large-mb", "1", "--samples", "8", "--wait", "0"],
            log: { line in lines.update { $0.append(line) } })
        #expect(!lines.value.contains { $0.contains("stopped") || $0.contains("cleanup problem") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).isEmpty)
    }

    private func temporaryTestFolder() throws -> (parent: URL, folder: TestFolder) {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = parent.appending(path: TestFolder.requiredName)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return (parent, try TestFolder(url))
    }
}
