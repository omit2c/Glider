import Foundation
import GliderEngine
import Testing
@testable import SMBProbe

@Suite(.timeLimit(.minutes(2))) struct SpeedBenchTests {
    private final class Place: Sendable {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var folder: URL { parent.appending(path: TestFolder.requiredName) }

        init() throws {
            setenv("GLIDER_NO_FLUSH", "1", 1)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: parent) }

        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }
        func make(_ name: String) throws { try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true) }
    }

    private static let tiny = [
        "--files", "250", "--serial-files", "125", "--parallel-files", "250", "--large-files", "2", "--large-mb", "1", "--rounds", "1",
    ]

    // MARK: Test set

    @Test func theTestSetIsDeepAndPartlyExcluded() {
        let folders = (0..<100_000).map(TestSet.folder)
        #expect((0..<100_000).allSatisfy { TestSet.isExcluded($0) == folders[$0].contains("/node_modules/") })
        #expect(folders.map { $0.split(separator: "/").count }.max() == TestSet.deepest + 2)
        let all = TestSet(count: 100_000).amount(excluding: false), some = TestSet(count: 100_000).amount(excluding: true)
        #expect(all.files == 100_000 && some.files == 40_000)
        #expect((1_700_000_000...1_900_000_000).contains(all.bytes))
        // A small sample has the same shape.
        #expect(TestSet(count: 125).amount(excluding: true).files == 50)
    }

    // MARK: Options and estimate

    @Test func optionsParse() throws {
        let options = try BenchOptions(["--serial-files", "10", "--estimate", "--workers", "4", "--output", "/tmp/table.md"])
        #expect(options.serialFiles == 10 && options.workers == 4 && options.onlyEstimates && !options.onlyCleans)
        #expect(options.output?.path == "/tmp/table.md")
        #expect(throws: OptionError.unknown("--fast")) { try BenchOptions(["--fast", "1"]) }
        #expect(throws: OptionError.missingValue("--files")) { try BenchOptions(["--files"]) }
        #expect(throws: OptionError.invalidValue("--rounds", "0")) { try BenchOptions(["--rounds", "0"]) }
    }

    @Test func theEstimateFitsTheMeasurements() {
        let serial = BenchEstimate.copying(files: 100_000, folders: 0, isParallel: false)
        let parallel = BenchEstimate.copying(files: 100_000, folders: 0, isParallel: true)
        #expect(serial.low > 7 * 3_600 && serial.high < 12 * 3_600)
        #expect(parallel.low > 3_600 && parallel.high < 5 * 3_600)
        let options = BenchOptions(), text = BenchEstimate(options).lines(options).joined()
        #expect(text.contains("not done: all 100000 files with one worker"))
        #expect(BenchEstimate(options).total.high < 3 * 3_600)
    }

    // MARK: Folder

    @Test func writesOnlyInsideATestFolderWithoutForeignContents() throws {
        let place = try Place()
        #expect(throws: BenchError.outsideTestFolder) { try BenchFolder.check(place.parent) }
        #expect(throws: BenchError.missingFolder) { try BenchFolder.check(place.folder.appending(path: "missing")) }
        for name in ["smb-probe-12345678", "bench-12345678", "inside"] { try place.make(name) }
        #expect(throws: BenchError.foreignContents("inside")) { try BenchFolder.check(place.folder) }
        _ = try BenchFolder.check(place.folder.appending(path: "inside"))
        // A link can lead out of it.
        let link = place.folder.appending(path: "inside/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: place.parent)
        #expect(throws: BenchError.outsideTestFolder) { try BenchFolder.check(link) }
    }

    @Test func cleaningRemovesOnlyWhatThisCommandCreated() async throws {
        let place = try Place()
        try place.make("bench-of someone else")
        let left = try BenchFolder(in: BenchFolder.check(place.folder))
        try Data("x".utf8).write(to: left.data.appending(path: "file"))
        try await SpeedBench.run([place.folder.path, "--clean"], log: { _ in })
        #expect(try place.names() == ["bench-of someone else"])
    }

    // MARK: Runs

    @Test func aSmallMeasurementWritesATableAndLeavesNothing() async throws {
        let place = try Place()
        let output = place.parent.appending(path: "table.md"), lines = Shared<[String]>([])
        try await SpeedBench.run([place.folder.path] + Self.tiny + ["--output", output.path], log: { line in lines.update { $0.append(line) } })
        let table = try String(contentsOf: output, encoding: .utf8)
        #expect(table.contains("| Small files, 1 worker | off | first | 125 |"))
        #expect(table.contains("| Small files, parallel | on | first | 100 |"))
        #expect(table.contains("| Large files, 2 at once | off | first | 2 |"))
        #expect(table.contains("| off | second, unchanged | 0 | 0 |"))
        // Each setting once: 125 + 50, 250 + 100 and twice 2.
        #expect(table.contains("529 copies were read back, 0 of them were wrong. The second runs copied 0 files."))
        #expect(table.contains("copied a sample of 125 small files"))
        // The parallel sample is the whole set here, so only the serial rows are extrapolated.
        let extrapolated = try #require(table.range(of: "## Extrapolated")).upperBound
        #expect(table[extrapolated...].contains("| Small files, 1 worker | off | 125 | 250 |"))
        #expect(!table[extrapolated...].contains("Small files, parallel"))
        #expect(try place.names().isEmpty)
        #expect(!lines.value.contains { $0.contains("problem:") })
    }

    @Test(arguments: ["creating the test set", "run folder", "1-"]) func itCanBeStoppedAtAnyTime(_ moment: String) async throws {
        let place = try Place()
        let run = Shared<Task<Void, any Error>?>(nil), lines = Shared<[String]>([])
        let task = Task {
            // The log may name the moment before the task is known here.
            while run.value == nil { await Task.yield() }
            try await SpeedBench.run([place.folder.path] + Self.tiny, log: { line in
                lines.update { $0.append(line) }
                if line.hasPrefix(moment) { run.value?.cancel() }
            })
        }
        run.update { $0 = task }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try place.names().isEmpty)
        #expect(lines.value.contains { $0.contains("stopped early") } == (moment == "1-"))
    }

    @Test func aTableComparesWithinARound() {
        func result(_ round: Int, isParallel: Bool, files: Int, transfer: Double) -> BenchResult {
            var result = BenchResult(setting: .init(load: .small, isParallel: isParallel, excluding: false), round: round)
            result.first = .init(files: files, folders: 0, bytes: 0, scan: 0.1, transfer: transfer)
            return result
        }
        var options = BenchOptions()
        options.rounds = 2
        // The connection was half as fast in the second round.
        let results = [
            result(1, isParallel: false, files: 300, transfer: 100), result(1, isParallel: true, files: 1_500, transfer: 125),
            result(2, isParallel: false, files: 300, transfer: 200), result(2, isParallel: true, files: 1_500, transfer: 250),
        ]
        let text = BenchTable(options: options, volume: "smbfs", results: results, scans: [:], isComplete: true).text
        #expect(text.contains("parallel copied 4.00 (4.00 to 4.00) times as many files per second"))
        #expect(text.contains("That reaches the target of 3."))
    }
}
