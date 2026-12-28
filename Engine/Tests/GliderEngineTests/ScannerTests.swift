import Foundation
import Testing
@testable import GliderEngine

@Suite struct ScannerTests {
    private let tree: TemporaryTree

    init() throws { tree = try TemporaryTree() }

    private func scan(
        rules: [Rule.Kind] = [], exceptions: [String] = [], thresholds: SuggestionThresholds = .init()
    ) async throws -> Inventory {
        let matcher = RuleMatcher(rules: rules.map { Rule(kind: $0) }, exceptions: try exceptions.map { try RelativePath($0) })
        return await Inventory(GliderEngine.SourceScanner(sources: [try tree.source()], matcher: matcher, thresholds: thresholds).scan())
    }

    @Test func reportsFilesFoldersAndLinksWithFacts() async throws {
        try tree.file("a/b.txt", size: 5)
        try tree.link("a/link", to: "b.txt")
        let result = try await scan()
        #expect(result.isComplete == true)
        #expect(result.paths == ["S", "S/a", "S/a/b.txt", "S/a/link"])
        var info = stat()
        #expect(lstat(tree.path("a/b.txt"), &info) == 0)
        let facts = try #require(result.entries["S/a/b.txt"])
        #expect(facts.kind == .file)
        #expect(facts.size == 5)
        #expect(facts.inode == info.st_ino)
        #expect(facts.mode == info.st_mode)
        #expect(facts.modifiedNanoseconds == Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
        #expect(!facts.isOffloaded)
        #expect(result.entries["S/a"]?.kind == .folder)
        #expect(result.entries["S/a/link"]?.kind == .link)
    }

    @Test func emptyFolderIsComplete() async throws {
        try tree.folder("empty")
        let result = try await scan()
        #expect(result.paths == ["S", "S/empty"])
        #expect(result.isComplete == true)
    }

    @Test func findsExceptionDeepInNodeModulesWithoutVisitingTheRest() async throws {
        try tree.file("app/node_modules/@me/lib/src/index.js")
        try tree.file("app/node_modules/other/deep/index.js")
        try tree.file("app/node_modules/@me/unrelated/index.js")
        // A visit would fail, so a complete scan proves the folder was left alone.
        chmod(tree.path("app/node_modules/other"), 0)
        defer { chmod(tree.path("app/node_modules/other"), 0o700) }
        let result = try await scan(rules: [.folderName("node_modules")], exceptions: ["S/app/node_modules/@me/lib"])
        #expect(result.isComplete == true)
        #expect(result.paths == [
            "S", "S/app", "S/app/node_modules", "S/app/node_modules/@me", "S/app/node_modules/@me/lib",
            "S/app/node_modules/@me/lib/src", "S/app/node_modules/@me/lib/src/index.js",
        ])
        #expect(result.skipped == ["S/app/node_modules/other": .excluded, "S/app/node_modules/@me/unrelated": .excluded])
    }

    @Test func unreadableFolderMakesTheScanIncomplete() async throws {
        try tree.file("locked/secret")
        try tree.file("open/file")
        chmod(tree.path("locked"), 0)
        defer { chmod(tree.path("locked"), 0o700) }
        let result = try await scan()
        #expect(result.isComplete == false)
        #expect(result.unreadable == ["S/locked": EACCES])
        #expect(result.paths.contains("S/open/file"))
    }

    @Test func doesNotFollowLinkLoops() async throws {
        try tree.file("a/file")
        try tree.link("a/loop", to: "..")
        let result = try await scan()
        #expect(result.paths == ["S", "S/a", "S/a/file", "S/a/loop"])
        #expect(result.isComplete == true)
    }

    @Test func missingRootMakesTheScanIncompleteButOthersContinue() async throws {
        try tree.file("file")
        let missing = ScanSource(name: try RelativePath("Gone"), url: tree.root.appending(path: "nope"))
        let scanner = GliderEngine.SourceScanner(sources: [missing, try tree.source()], matcher: RuleMatcher(rules: [], exceptions: []))
        let result = await Inventory(scanner.scan())
        #expect(result.unreadable == ["Gone": ENOENT])
        #expect(result.paths == ["S", "S/file"])
        #expect(result.isComplete == false)
    }

    @Test func rootThatIsALinkOrFileIsNotScanned() async throws {
        try tree.file("real/file")
        try tree.link("link", to: "real")
        for name in ["link", "real/file"] {
            let source = ScanSource(name: try RelativePath("S"), url: tree.root.appending(path: name))
            let result = await Inventory(GliderEngine.SourceScanner(sources: [source], matcher: RuleMatcher(rules: [], exceptions: [])).scan())
            #expect(result.unreadable == ["S": ENOTDIR])
            #expect(result.paths.isEmpty)
            #expect(result.isComplete == false)
        }
    }

    /// The small buffer holds the scan at the first event, so the change always happens midway.
    @Test(arguments: [true, false])
    func rootVanishingDuringTheScanMakesItIncomplete(hasSubfolders: Bool) async throws {
        for index in 0..<5 { try tree.file(hasSubfolders ? "\(index)/file" : "\(index)") }
        let scanner = GliderEngine.SourceScanner(
            sources: [try tree.source()], matcher: RuleMatcher(rules: [], exceptions: []), bufferedEvents: 1
        )
        var events = scanner.scan().makeAsyncIterator()
        var result = Inventory()
        while result.entries.count < 3, let event = await events.next() { result.add(event) }
        let moved = tree.root.path + "-moved"
        #expect(rename(tree.root.path, moved) == 0)
        defer { rename(moved, tree.root.path) }
        while let event = await events.next() { result.add(event) }
        #expect(result.isComplete == false)
        #expect(result.unreadable["S"] == ENOENT)
    }

    @Test func keepsNamesByteForByte() async throws {
        let names = ["nfc/caf\u{E9}", "nfd/cafe\u{301}", "line\nbreak", " space ", "\u{1F600}"]
        for name in names { try tree.file(name) }
        let result = try await scan()
        #expect(result.isComplete == true)
        for name in names { #expect(try result.exactPaths.contains(RelativePath("S/" + name))) }
    }

    @Test func reportsSpecialFilesAsSkipped() async throws {
        #expect(mkfifo(tree.path("pipe"), 0o600) == 0)
        let result = try await scan()
        #expect(result.skipped == ["S/pipe": .specialFile])
        #expect(result.isComplete == true)
    }

    @Test func reportsOtherVolumesWithoutEnteringThem() async throws {
        try tree.folder("mount")
        let image = tree.root.path + ".dmg"
        defer { unlink(image) }
        try run("/usr/bin/hdiutil", "create", "-quiet", "-size", "2m", "-fs", "HFS+", "-volname", "GliderScanTest", image)
        try run("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", tree.path("mount"), image)
        defer { try? run("/usr/bin/hdiutil", "detach", "-quiet", "-force", tree.path("mount")) }
        try tree.file("mount/inside")
        let result = try await scan()
        #expect(result.paths == ["S"])
        #expect(result.skipped == ["S/mount": .otherVolume])
        #expect(result.isComplete == true)
    }

    @Test func preparesItsOwnThread() async throws {
        let names = Recorder()
        let scanner = GliderEngine.SourceScanner(
            sources: [try tree.source()], matcher: RuleMatcher(rules: [], exceptions: []),
            prepareThread: { names.add(Thread.current.name ?? "") }
        )
        #expect(await Inventory(scanner.scan()).isComplete == true)
        #expect(names.values == [SourceScanner.threadName])
    }

    @Test(.timeLimit(.minutes(1))) func cancellationEndsTheStreamAndTheThread() async throws {
        for index in 0..<50 { try tree.file("\(index)/file") }
        weak var threadState: Recorder?
        let source = try tree.source()
        let task: Task<Inventory, Never>
        do {
            let state = Recorder()
            threadState = state
            let scanner = GliderEngine.SourceScanner(
                sources: [source], matcher: RuleMatcher(rules: [], exceptions: []), bufferedEvents: 1,
                prepareThread: { state.add("started") }
            )
            let events = scanner.scan()
            task = Task {
                var result = Inventory()
                for await event in events {
                    result.add(event)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return result
            }
        }
        let result = await task.value
        #expect(result.isComplete == nil)
        #expect(result.paths.count < 10)
        while threadState != nil { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test(.timeLimit(.minutes(1))) func abandoningTheStreamEndsTheThread() async throws {
        for index in 0..<50 { try tree.file("\(index)/file") }
        weak var threadState: Recorder?
        do {
            let state = Recorder()
            threadState = state
            let scanner = GliderEngine.SourceScanner(
                sources: [try tree.source()], matcher: RuleMatcher(rules: [], exceptions: []), bufferedEvents: 1,
                prepareThread: { state.add("started") }
            )
            for await _ in scanner.scan() { break }
        }
        while threadState != nil { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func suggestsConspicuousFolders() async throws {
        for index in 0..<6 { try tree.file("work/photos/\(index)", size: 100) }
        try tree.file("work/film/big", size: 6_000)
        try tree.file("work/web/node_modules/a/dist/x")
        try tree.file("work/notes")
        var thresholds = SuggestionThresholds()
        thresholds.files = 5
        thresholds.bytes = 5_000
        let result = try await scan(thresholds: thresholds)
        #expect(result.suggestions.mapValues(\.reasons) == [
            "S/work/photos": [.manyFiles], "S/work/film": [.largeSize], "S/work/web/node_modules": [.buildFolder],
        ])
        #expect(result.suggestions["S/work/photos"]?.fileCount == 6)
        #expect(result.suggestions["S/work/film"]?.byteCount == 6_000)
    }
}

@Suite struct SuggestionFinderTests {
    private indirect enum Item {
        case file(Int64)
        case folder(String, [Item])

        var reversed: Item {
            guard case .folder(let name, let items) = self else { return self }
            return .folder(name, items.reversed().map(\.reversed))
        }
    }

    private func files(_ count: Int, _ size: Int64 = 1_000_000) -> [Item] { Array(repeating: .file(size), count: count) }

    private func suggestions(_ item: Item, _ change: (inout SuggestionThresholds) -> Void) throws -> [String: Set<FolderSuggestion.Reason>] {
        var thresholds = SuggestionThresholds(files: .max, bytes: .max, smallFiles: .max, depth: .max, folderNames: [])
        change(&thresholds)
        var finder = SuggestionFinder(thresholds: thresholds)
        var found: [String: Set<FolderSuggestion.Reason>] = [:]
        func visit(_ item: Item, in parent: RelativePath?) throws {
            switch item {
            case .file(let size): finder.addFile(size: size)
            case .folder(let name, let items):
                let path = try parent?.appending(Array(name.utf8)) ?? RelativePath(name)
                finder.enter(path, canBeSuggested: parent != nil)
                for item in items { try visit(item, in: path) }
                if let suggestion = finder.leave() { found[suggestion.path.description] = suggestion.reasons }
            }
        }
        try visit(item, in: nil)
        return found
    }

    @Test func hasTheAgreedDefaults() {
        #expect(SuggestionThresholds().files == 10_000)
        #expect(SuggestionThresholds().bytes == 5_000_000_000)
    }

    @Test func reachesThresholdExactly() throws {
        let tree = Item.folder("S", [.folder("a", files(9)), .folder("b", files(10))])
        #expect(try suggestions(tree) { $0.files = 10 } == ["S/b": [.manyFiles]])
    }

    @Test func ancestorsAreJudgedWithoutSuggestedParts() throws {
        let big = Item.folder("big", files(10))
        #expect(try suggestions(.folder("S", [.folder("a", [.folder("b", [big] + files(9))])])) { $0.files = 10 } == ["S/a/b/big": [.manyFiles]])
        #expect(try suggestions(.folder("S", [.folder("a", [big] + files(10))])) { $0.files = 10 } == [
            "S/a": [.manyFiles], "S/a/big": [.manyFiles],
        ])
    }

    @Test func addsUpSmallSubfolders() throws {
        let tree = Item.folder("S", [.folder("a", (0..<5).map { .folder("\($0)", files(2)) })])
        #expect(try suggestions(tree) { $0.files = 10 } == ["S/a": [.manyFiles]])
    }

    @Test func countsSmallFilesSeparately() throws {
        let tree = Item.folder("S", [.folder("a", files(5, 10)), .folder("b", files(5))])
        #expect(try suggestions(tree) { $0.smallFiles = 5 } == ["S/a": [.manySmallFiles]])
    }

    @Test func suggestsDeepTreesOnce() throws {
        let deep = (0..<5).reversed().reduce(Item.file(1)) { .folder("\($1)", [$0]) }
        #expect(try suggestions(.folder("S", [deep])) { $0.depth = 3 } == ["S/0/1": [.deep]])
    }

    @Test func suggestsOnlyTheOutermostBuildFolder() throws {
        let inner = Item.folder("dist", files(10))
        let tree = Item.folder("S", [.folder("p", [.folder("node_modules", [.folder("x", [inner])]), .folder("dist", [])])])
        let found = try suggestions(tree) { $0.files = 10; $0.folderNames = ["node_modules", "dist"] }
        #expect(found == ["S/p/node_modules": [.buildFolder, .manyFiles]])
    }

    @Test func neverSuggestsTheSource() throws {
        #expect(try suggestions(.folder("dist", files(10))) { $0.files = 10; $0.folderNames = ["dist"] } == [:])
    }

    @Test func orderOfFoldersDoesNotMatter() throws {
        let tree = Item.folder("S", [
            .folder("a", [.folder("b", files(10)), .folder("c", files(4)), .folder("d", files(7))]),
            .folder("e", files(9)), .folder("dist", files(3)), .file(1),
        ])
        let change = { (thresholds: inout SuggestionThresholds) in thresholds.files = 10; thresholds.folderNames = ["dist"] }
        let found = try suggestions(tree, change)
        #expect(found == ["S/a": [.manyFiles], "S/a/b": [.manyFiles], "S/dist": [.buildFolder]])
        #expect(try suggestions(tree.reversed, change) == found)
    }
}

@Suite struct SourceOverlapTests {
    private func source(_ path: String) throws -> ScanSource {
        ScanSource(name: try RelativePath("S"), url: URL(filePath: path, directoryHint: .isDirectory))
    }

    @Test func findsNestedAndIdenticalSources() throws {
        let sources = try ["/a/b", "/a", "/a/bc", "/x/", "/x"].map(source)
        let found = SourceOverlap.find(in: sources)
        #expect(Set(found) == [
            SourceOverlap(outer: 1, inner: 0, isIdentical: false), SourceOverlap(outer: 1, inner: 2, isIdentical: false),
            SourceOverlap(outer: 3, inner: 4, isIdentical: true),
        ])
    }

    @Test func treatsSpellingsOfOnePathAsIdentical() throws {
        let found = SourceOverlap.find(in: try [source("/Caf\u{E9}"), source("/cafe\u{301}")])
        #expect(found == [SourceOverlap(outer: 0, inner: 1, isIdentical: true)])
    }

    @Test func rootContainsEverything() throws {
        #expect(SourceOverlap.find(in: try [source("/a"), source("/")]) == [SourceOverlap(outer: 1, inner: 0, isIdentical: false)])
    }
}

/// Everything one scan reported.
private struct Inventory: Sendable {
    var entries: [String: FileFacts] = [:]
    var exactPaths: Set<RelativePath> = []
    var offloadedPackages: Set<String> = []
    var unreadable: [String: Int32] = [:]
    var skipped: [String: SkipReason] = [:]
    var suggestions: [String: FolderSuggestion] = [:]
    var isComplete: Bool?

    var paths: Set<String> { Set(entries.keys) }

    init() {}

    init(_ events: ScanEvents) async {
        for await event in events { add(event) }
    }

    mutating func add(_ event: ScanEvent) {
        switch event {
        case .entry(let entry):
            entries[entry.path.description] = entry.facts
            exactPaths.insert(entry.path)
        case .offloadedPackage(let entry): offloadedPackages.insert(entry.path.description)
        case .unreadable(let path, let code): unreadable[path.description] = code
        case .skipped(let path, let reason): skipped[path.description] = reason
        case .suggestion(let suggestion): suggestions[suggestion.path.description] = suggestion
        case .finished(let isComplete): self.isComplete = isComplete
        }
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var values: [String] { lock.withLock { stored } }
    func add(_ value: String) { lock.withLock { stored.append(value) } }
}

/// Uses C calls, because Foundation may change the Unicode form of names.
private final class TemporaryTree: Sendable {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "glider-scan-\(UUID().uuidString)")
        try check(mkdir(root.path, 0o700))
    }

    deinit { try? FileManager.default.removeItem(atPath: root.path) }

    func source() throws -> ScanSource { ScanSource(name: try RelativePath("S"), url: root) }
    func path(_ relative: String) -> String { root.path + "/" + relative }

    func folder(_ relative: String) throws {
        var current = root.path
        for part in relative.split(separator: "/") {
            current += "/" + part
            if mkdir(current, 0o700) != 0, errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
    }

    func file(_ relative: String, size: off_t = 0) throws {
        if let slash = relative.lastIndex(of: "/") { try folder(String(relative[..<slash])) }
        let file = open(path(relative), O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
        try check(file)
        defer { close(file) }
        try check(ftruncate(file, size))
    }

    func link(_ relative: String, to target: String) throws { try check(symlink(target, path(relative))) }
}

private func check(_ result: Int32) throws {
    if result < 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
}

private func run(_ tool: String, _ arguments: String...) throws {
    let process = try Process.run(URL(filePath: tool), arguments: arguments)
    process.waitUntilExit()
    if process.terminationStatus != 0 { throw CocoaError(.executableLoad) }
}
