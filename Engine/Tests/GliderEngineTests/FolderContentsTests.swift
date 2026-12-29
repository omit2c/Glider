import Foundation
import Testing
@testable import GliderEngine

@Suite struct FolderContentsTests {
    private let tree: TemporaryTree
    private let root = try! RelativePath("S/GIT")

    init() throws { tree = try TemporaryTree() }

    private func files(_ count: Int, _ type: String, in folder: String, size: off_t = 0) throws {
        for number in 0..<count { try tree.file("\(folder)/\(number).\(type)", size: size) }
    }

    private func read(
        _ rules: [Rule.Kind] = [], exceptions: [String] = [], thresholds: SuggestionThresholds = .init(), order: FolderContents.Order = .files,
        as path: RelativePath? = nil
    ) async throws -> FolderContents {
        let matcher = RuleMatcher(rules: rules.map { Rule(kind: $0) }, exceptions: try exceptions.map { try RelativePath($0) })
        return try #require(await FolderContents.read(path ?? root, at: tree.root, matcher: matcher, thresholds: thresholds, order: order))
    }

    @Test func addsUpFoldersAndNamesTheirFiles() async throws {
        try files(3, "swift", in: "app/Sources")
        try files(1, "png", in: "app", size: 100)
        try files(2, "TXT", in: "notes", size: 5)
        try tree.file("README")
        try tree.folder("empty/deep")
        try files(4, "js", in: "app/node_modules")
        let contents = try await read([.folderName("node_modules")])
        #expect(contents.isComplete && contents.groups.isEmpty)
        #expect(contents.folder.size == .init(files: 7, bytes: 110) && contents.looseFiles == .init(files: 1, bytes: 0))
        #expect(contents.folder.fileExtensions == ["swift", "txt", "png"])
        #expect(contents.folder.folders?.map(\.path.description) == ["S/GIT/app", "S/GIT/notes"])
        #expect(contents.folder.folders?[0].folders?.map(\.size.files) == [3] && contents.folder.folders?[1].folders == nil)
        let bySize = try await read([.folderName("node_modules")], order: .bytes)
        #expect(bySize.folder.fileExtensions == ["png", "txt", "swift"])
    }

    @Test func findsEachKind() async throws {
        try files(30, "obj", in: "one/Debug")
        try files(30, "tlog", in: "two/deep/Debug/x")
        try files(60, "js", in: "site/node_modules/lib")
        try files(50, "log", in: "server/logs")
        try files(50, "strings", in: "Updates/Tool.app/Contents")
        try files(50, "h", in: "Parts/Sparkle.framework")
        try files(50, "bin", in: "tool/.cache")
        for name in ["a", "b", "c"] {
            try files(20, "swift", in: "Dependencies/\(name)/Sources")
            try tree.file("Dependencies/\(name)/LICENSE.md")
        }
        let groups = try await read().groups
        #expect(Dictionary(uniqueKeysWithValues: groups.map { ($0.name, $0.kind) }) == [
            "Debug": .buildOutput, "node_modules": .otherCode, "logs": .logs, ".app": .finishedApps, ".framework": .otherCode,
            ".cache": .caches, "Dependencies": .otherCode,
        ])
        let debug = try #require(groups.first { $0.name == "Debug" })
        #expect(debug.size.files == 60 && debug.folders.map(\.path.description) == ["S/GIT/one/Debug", "S/GIT/two/deep/Debug"])
    }

    @Test func leavesOutWhatOnlyLooksLikeIt() async throws {
        try files(60, "swift", in: "Debug")
        try files(60, "pdf", in: "logs")
        try files(60, "swift", in: "projects/mine")
        try tree.file("projects/mine/LICENSE")
        // Too little to be worth a line.
        try files(49, "js", in: "site/vendor")
        #expect(try await read().groups.isEmpty)
        try tree.file("site/vendor/large.js", size: 10_000_000)
        #expect(try await read().groups.map(\.name) == ["vendor"])
    }

    @Test func countsEveryFileOnceAndTellsAboutLookalikes() async throws {
        try files(40, "o", in: "app/Debug")
        try files(40, "js", in: "app/Debug/vendor")
        try files(1, "swift", in: "views/Debug")
        let groups = try await read().groups
        #expect(groups.map(\.name) == ["Debug"])
        #expect(groups[0].size.files == 80 && groups[0].folders.count == 1 && groups[0].lookalikes == 1)
    }

    @Test func itsRulesLeaveOutTheGroup() async throws {
        try files(60, "o", in: "one/two/Debug")
        try files(60, "h", in: "Updates/Tool.app/Contents")
        try files(3, "swift", in: "one")
        for group in try await read().groups {
            for rule in [try #require(group.ruleInside), group.ruleEverywhere] {
                let rest = try await read([rule])
                #expect(rest.folder.size.files == 63 && !rest.groups.contains { $0.name == group.name })
            }
        }
        // The rule for one folder does not reach into another one.
        let inside = try #require(try await read().groups.first { $0.name == "Debug" }?.ruleInside)
        #expect(try await read([inside], as: RelativePath("S/Other")).folder.size.files == 123)
        #expect(try await read(as: RelativePath("S/What?")).groups.allSatisfy { $0.ruleInside == nil })
    }

    @Test func anExceptionIsNoCandidate() async throws {
        try files(60, "js", in: "a/vendor")
        let contents = try await read(exceptions: ["S/GIT/a/vendor"])
        #expect(contents.groups.isEmpty)
        #expect(contents.folder.folders?[0].canBeExcluded == true && contents.folder.folders?[0].folders?[0].canBeExcluded == false)
    }

    @Test func saysWhetherTheFolderIsStillConspicuous() async throws {
        try files(6, "txt", in: "a")
        try files(6, "txt", in: "b")
        let thresholds = SuggestionThresholds(files: 10)
        #expect(try await read(thresholds: thresholds).suggestions.map(\.path) == [root])
        #expect(try await read([.path(RelativePath("S/GIT/a"))], thresholds: thresholds).suggestions.isEmpty)
    }

    @Test func tellsWhatCouldNotBeRead() async throws {
        try files(2, "txt", in: "open")
        try tree.file("locked/secret")
        chmod(tree.path("locked"), 0)
        defer { chmod(tree.path("locked"), 0o700) }
        let contents = try await read()
        #expect(!contents.isComplete && contents.folder.size.files == 2)
        let gone = await FolderContents.read(
            root, at: tree.root.appending(path: "gone"), matcher: RuleMatcher(rules: [], exceptions: []), thresholds: .init(), order: .files)
        #expect(gone == nil)
    }
}
