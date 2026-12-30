import Foundation
import Synchronization
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(5))) struct RestoreTests {
    private let files = FileManager.default

    private func restore(
        _ backup: BackupFixture, _ selection: RestoreSelection, to target: RestoreTarget, _ choices: RestoreChoices = .init()
    ) async throws -> RestoreReport {
        let service = try RestoreService(backup.location())
        return try await service.restore(service.plan(selection, to: target), choices: choices)
    }

    private func original(_ backup: BackupFixture) -> RestoreTarget { .original(["S": backup.source]) }
    private func new(_ backup: BackupFixture) -> URL { backup.root.appending(path: "restored") }

    private func copy(_ backup: BackupFixture, _ name: String) -> URL { backup.set.appending(path: "Current/S/\(name)") }

    private func requireSuccess(_ report: RestoreReport, _ location: SourceLocation = #_sourceLocation) {
        #expect(report.failure == nil, sourceLocation: location)
        #expect(report.problems.isEmpty, sourceLocation: location)
        #expect(!report.wasCanceled, sourceLocation: location)
    }

    // MARK: States

    /// The acceptance example of the design: nothing is left of the first Mac but the destination.
    @Test func theThreeDaysComeBackAfterTheCatalogIsLost() async throws {
        let backup = try BackupFixture(.versioned)
        var days: [(run: Int64, state: [String: String])] = []
        func day(_ change: () throws -> Void) async throws {
            try change()
            try await days.append((#require(backup.run().run), backup.contents(of: backup.source)))
        }
        try await day {
            try backup.write("A1", to: "A")
            try backup.write("B", to: "B")
        }
        try await day {
            try backup.write("A 2", to: "A")
            try backup.write("C", to: "C")
        }
        try await day { try backup.remove("B") }
        try backup.loseCatalog()
        try files.removeItem(at: backup.source)
        try await backup.importCatalog()

        let before = try backup.contents(of: backup.set)
        for (run, state) in days {
            let folder = backup.root.appending(path: "day \(run)")
            let report = try await restore(backup, .state(run), to: .folder(folder))
            requireSuccess(report)
            #expect(report.restored.files == state.count)
            #expect(try backup.contents(of: folder.appending(path: "S")) == state)
            #expect(try files.contentsOfDirectory(atPath: folder.path) == ["S"])
        }
        #expect(days.map(\.state) == [["A": "file A1", "B": "file B"], ["A": "file A 2", "B": "file B", "C": "file C"], ["A": "file A 2", "C": "file C"]])
        #expect(try backup.contents(of: backup.set) == before)
    }

    @Test func metadataComesBackToo() async throws {
        let backup = try BackupFixture(.versioned)
        let old = Date(timeIntervalSince1970: 1_000_000_000), older = Date(timeIntervalSince1970: 100_000_000)
        try backup.write("tool", to: "folder/tool", modified: old)
        #expect(setxattr(backup.source.appending(path: "folder/tool").path, "org.glider.test", "value", 5, 0, 0) == 0)
        #expect(chmod(backup.source.appending(path: "folder/tool").path, 0o750) == 0)
        try files.createDirectory(at: backup.source.appending(path: "folder/empty"), withIntermediateDirectories: true)
        symlink("/nowhere/at all", backup.source.appending(path: "folder/link").path)
        try files.setAttributes([.modificationDate: older, .posixPermissions: 0o555], ofItemAtPath: backup.source.appending(path: "folder").path)
        defer { chmod(backup.source.appending(path: "folder").path, 0o755) }
        let run = try #require(await backup.run().run)

        let report = try await restore(backup, .item(path("folder"), source: 1, run: run), to: .folder(new(backup)))
        requireSuccess(report)
        #expect(report.attributeLosses.isEmpty)
        let folder = new(backup).appending(path: "folder")
        defer { chmod(folder.path, 0o755) }
        #expect(try backup.contents(of: folder) == ["tool": "file tool", "empty": "folder", "link": "link to /nowhere/at all"])
        var info = stat()
        #expect(lstat(folder.path, &info) == 0 && info.st_mode & 0o777 == 0o555 && info.st_mtimespec.tv_sec == 100_000_000)
        #expect(lstat(folder.appending(path: "tool").path, &info) == 0 && info.st_mode & 0o777 == 0o750 && info.st_mtimespec.tv_sec == 1_000_000_000)
        var value = [UInt8](repeating: 0, count: 10)
        #expect(getxattr(folder.appending(path: "tool").path, "org.glider.test", &value, 10, 0, 0) == 5)
    }

    /// They come from the catalog, so it does not matter what the destination made of them.
    @Test func creationDatesAndFinderFlagsComeBack() async throws {
        let backup = try BackupFixture(.versioned)
        let created = Date(timeIntervalSince1970: 1_600_000_000), modified = Date(timeIntervalSince1970: 1_500_000_000)
        for name in ["plain", "locked", "hidden", "folder/inside", "Text.rtfd/TXT.rtf"] { try backup.write(name, to: name) }
        symlink("/nowhere", backup.source.appending(path: "link").path)
        let flags = ["locked": UInt32(UF_IMMUTABLE), "hidden": UInt32(UF_HIDDEN), "folder": UInt32(UF_IMMUTABLE), "Text.rtfd/TXT.rtf": UInt32(UF_IMMUTABLE)]
        func unlock(_ folder: URL) { for name in flags.keys { chflags(folder.appending(path: name).path, 0) } }
        let source = try OpenFolder(descriptor: open(backup.source.path, O_RDONLY))
        // The folder last, because its contents change its date.
        for name in ["plain", "locked", "hidden", "folder/inside", "Text.rtfd/TXT.rtf", "link", "Text.rtfd", "folder"] {
            #expect(source.setAttributes(
                of: path(name), modifiedNanoseconds: 1_500_000_000_000_000_000, createdNanoseconds: 1_600_000_000_000_000_000, mode: nil))
            if let flags = flags[name] { #expect(chflags(backup.source.appending(path: name).path, flags) == 0) }
        }
        let report = await backup.run()
        #expect(report.status == .complete && report.metadataLosses.isEmpty, "\(report)")
        let restored = new(backup).appending(path: "S")
        defer {
            unlock(backup.source)
            unlock(restored)
        }
        let copy = copy(backup, "locked")
        var info = stat()
        #expect(lstat(copy.path, &info) == 0 && info.st_birthtimespec.tv_sec == 1_600_000_000 && info.st_flags & UInt32(UF_IMMUTABLE) == 0)
        for name in ["plain", "locked"] {
            try files.setAttributes([.creationDate: Date.now], ofItemAtPath: self.copy(backup, name).path)
        }

        requireSuccess(try await restore(backup, .state(#require(report.run)), to: .folder(new(backup))))
        for name in ["plain", "locked", "hidden", "folder", "folder/inside", "Text.rtfd", "Text.rtfd/TXT.rtf", "link"] {
            #expect(lstat(restored.appending(path: name).path, &info) == 0, "\(name)")
            #expect(info.st_birthtimespec.tv_sec == Int(created.timeIntervalSince1970), "\(name)")
            #expect(info.st_mtimespec.tv_sec == Int(modified.timeIntervalSince1970), "\(name)")
            #expect(info.st_flags & UInt32(UF_IMMUTABLE | UF_HIDDEN) == flags[name] ?? 0, "\(name)")
        }
    }

    @Test func aDeletedFolderIsRestoredAsItWasBefore() async throws {
        for strategy in Strategy.allCases {
            let backup = try BackupFixture(strategy)
            for name in ["keep", "gone/a", "gone/b/c"] { try backup.write(name, to: name) }
            _ = await backup.run()
            try backup.remove("gone")
            _ = await backup.run()
            let catalog = try backup.catalog()
            let folder = try #require(try await catalog.history(of: path("gone"), source: 1).first)
            let report = try await restore(backup, .version(folder.id), to: original(backup))
            requireSuccess(report)
            #expect(try backup.contents(of: backup.source.appending(path: "gone")) == ["a": "file gone/a", "b": "folder", "b/c": "file gone/b/c"])
        }
    }

    @Test func aRunWithOmissionsNamesTheOlderVersionAndItsDate() async throws {
        let backup = try BackupFixture(.versioned)
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try backup.write("old", to: "file", modified: date)
        _ = await backup.run()
        try backup.write("newer, unreadable", to: "file")
        try backup.write("never read", to: "other")
        for name in ["file", "other"] { chmod(backup.source.appending(path: name).path, 0) }
        defer { for name in ["file", "other"] { chmod(backup.source.appending(path: name).path, 0o644) } }
        let report = await backup.run()
        #expect(report.status == .omissions)

        let service = try RestoreService(backup.location())
        let plan = try await service.plan(.state(#require(report.run)), to: .folder(new(backup)))
        #expect(plan.substitutes.map(\.version.path) == [path("file")])
        #expect(plan.substitutes.map(\.date) == [date])
        #expect(plan.omitted.map(\.path) == [path("other")])
        requireSuccess(await service.restore(plan))
        #expect(try backup.contents(of: new(backup).appending(path: "S")) == ["file": "file old"])
    }

    // MARK: Conflicts

    private func conflicting() async throws -> (BackupFixture, Catalog.Run.ID) {
        let backup = try BackupFixture(.versioned)
        try backup.write("old contents", to: "sub/Quote.pdf")
        try backup.write("same", to: "sub/same")
        try backup.write("gone", to: "sub/gone")
        let run = try #require(await backup.run().run)
        try backup.write("newer contents", to: "sub/Quote.pdf")
        try backup.write("additional", to: "sub/additional")
        try backup.remove("sub/gone")
        return (backup, run)
    }

    @Test(arguments: [ConflictChoice.skip, .keepBoth, .replace]) func everyChoiceAtTheOriginalPlace(_ choice: ConflictChoice) async throws {
        let (backup, run) = try await conflicting()
        let service = try RestoreService(backup.location())
        let plan = try await service.plan(.item(path("sub"), source: 1, run: run), to: original(backup))
        #expect(plan.conflicts.map { $0.url.lastPathComponent }.sorted() == ["Quote.pdf", "same"])
        let conflict = try #require(plan.conflicts.first { $0.url.lastPathComponent == "Quote.pdf" })
        #expect(!conflict.looksIdentical && conflict.canBeReplaced)
        #expect(plan.conflicts.contains { $0.looksIdentical })

        // Nothing is replaced without being asked, and what is not chosen is skipped.
        let report = await service.restore(plan, choices: .init(items: [conflict.id: choice]))
        requireSuccess(report)
        #expect(report.identical == 1)
        var expected = ["additional": "file additional", "Quote.pdf": "file newer contents", "same": "file same", "gone": "file gone"]
        switch choice {
        case .skip: #expect(report.skipped.map(\.lastPathComponent) == ["Quote.pdf"])
        case .keepBoth:
            expected["Quote (restored).pdf"] = "file old contents"
            #expect(report.renamed.map(\.url.lastPathComponent) == ["Quote (restored).pdf"])
        case .replace: expected["Quote.pdf"] = "file old contents"
        }
        #expect(try backup.contents(of: backup.source.appending(path: "sub")) == expected)
    }

    @Test func aSecondCopyGetsAnotherName() async throws {
        let (backup, run) = try await conflicting()
        for _ in 0..<2 {
            _ = try await restore(backup, .item(path("sub/Quote.pdf"), source: 1, run: run), to: original(backup), .init(others: .keepBoth))
        }
        #expect(try backup.contents(of: backup.source.appending(path: "sub"))["Quote (restored 2).pdf"] == "file old contents")
        // A long name is cut between two characters.
        let long = try RelativePath("a/" + String(repeating: "é", count: 125) + ".pdf")
        let name = try RestoreFolder.name(long, "restored", 1)
        #expect(name.name.count <= 255)
        #expect(String(validating: name.bytes, as: UTF8.self)?.hasSuffix("é (restored).pdf") == true)
        #expect(try RestoreFolder.name(path(".hidden"), "restored", 1) == path(".hidden (restored)"))
    }

    /// As in the sandbox.
    @Test func theTemporaryFolderCanBeInsideTheTarget() throws {
        let target = FileManager.default.temporaryDirectory.appending(path: "target-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: target) }
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: target.path) }
        do {
            let folder = try RestoreFolder(target, staysInside: true)
            let hidden = try #require(try names().first)
            #expect(hidden.hasPrefix(".") && hidden.hasSuffix(".nosync"))
            try Data("new".utf8).write(to: target.appending(path: hidden).appending(path: "1"))
            try folder.publish(RelativePath("1"), at: RelativePath("file"))
        }
        #expect(try names() == ["file"])
    }

    @Test func whatHasChangedSinceThePlanIsNotReplaced() async throws {
        let (backup, run) = try await conflicting()
        let service = try RestoreService(backup.location())
        let plan = try await service.plan(.item(path("sub"), source: 1, run: run), to: original(backup))
        try backup.write("written after the question", to: "sub/Quote.pdf")
        try backup.write("new here", to: "sub/gone")
        let report = await service.restore(plan, choices: .init(others: .replace))
        #expect(report.problems.map(\.reason) == [.changedMeanwhile, .placeTaken])
        let found = try backup.contents(of: backup.source.appending(path: "sub"))
        #expect(found["Quote.pdf"] == "file written after the question")
        #expect(found["gone"] == "file new here")
    }

    @Test func filesAndFoldersInEachOthersPlace() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("in folder", to: "was folder/file")
        try backup.write("file", to: "was file")
        let run = try #require(await backup.run().run)
        for name in ["was folder", "was file"] { try backup.remove(name) }
        try backup.write("now a file", to: "was folder")
        try backup.write("valuable", to: "was file/additional")
        let now = try backup.contents(of: backup.source)

        let skipped = try await restore(backup, .state(run), to: original(backup))
        requireSuccess(skipped)
        #expect(skipped.skipped.count == 2)
        #expect(try backup.contents(of: backup.source) == now)

        // A folder would have to go with everything in it, so that is refused.
        let replaced = try await restore(backup, .state(run), to: original(backup), .init(others: .replace))
        #expect(replaced.problems == [.init(path: path("S/was file"), reason: .folderInTheWay)])
        let found = try backup.contents(of: backup.source)
        #expect(found["was folder/file"] == "file in folder")
        #expect(found["was file/additional"] == "file valuable")

        try backup.remove("was folder")
        try backup.write("now a file", to: "was folder")
        requireSuccess(try await restore(backup, .state(run), to: original(backup), .init(others: .keepBoth)))
        #expect(try backup.contents(of: backup.source)["was folder (restored)/file"] == "file in folder")
        #expect(try backup.contents(of: backup.source)["was file (restored)"] == "file file")
    }

    @Test func missingFoldersAreNeverReplacedByNewOnes() async throws {
        let (backup, run) = try await conflicting()
        try files.removeItem(at: backup.source)
        await #expect(throws: DestinationError.missingDestination) { try await restore(backup, .state(run), to: original(backup)) }
        await #expect(throws: RestoreError.missingFolder(source: "S")) { try await restore(backup, .state(run), to: .original([:])) }
        await #expect(throws: RestoreError.targetInsideBackupSet) {
            try await restore(backup, .state(run), to: .folder(backup.set.appending(path: "Current/new")))
        }
        #expect(!files.fileExists(atPath: backup.source.path))
    }

    // MARK: Damage

    @Test func aDamagedCopyNeverReplacesAGoodFile() async throws {
        let backup = try BackupFixture(.versioned)
        for name in ["damaged", "shorter", "missing", "linked", "good"] { try backup.write("backed up", to: name) }
        let run = try #require(await backup.run().run)
        for name in ["damaged", "shorter", "missing", "linked", "good"] { try backup.write("still good", to: name) }
        // The same size and time, like a disk that forgets.
        let time = try files.attributesOfItem(atPath: copy(backup, "damaged").path)[.modificationDate]!
        try Data("backed uq".utf8).write(to: copy(backup, "damaged"))
        try files.setAttributes([.modificationDate: time], ofItemAtPath: copy(backup, "damaged").path)
        try Data("back".utf8).write(to: copy(backup, "shorter"))
        let secret = backup.root.appending(path: "secret")
        try Data("backed up".utf8).write(to: secret)
        for name in ["missing", "linked"] { try files.removeItem(at: copy(backup, name)) }
        symlink(secret.path, copy(backup, "linked").path)

        let report = try await restore(backup, .state(run), to: original(backup), .init(others: .replace))
        #expect(report.problems == [
            .init(path: path("S/damaged"), reason: .damaged), .init(path: path("S/linked"), reason: .damaged),
            .init(path: path("S/missing"), reason: .missing), .init(path: path("S/shorter"), reason: .damaged),
        ])
        #expect(report.restored.files == 1)
        let found = try backup.contents(of: backup.source)
        for name in ["damaged", "shorter", "missing", "linked"] { #expect(found[name] == "file still good") }
        #expect(found["good"] == "file backed up")
        #expect(found.count == 5)
    }

    @Test func contentsThatAreNotKeptAreNamedBeforehand() async throws {
        let backup = try BackupFixture(.mirror)
        try backup.write("old", to: "a")
        try backup.write("same", to: "b")
        let run = try #require(await backup.run().run)
        try backup.write("newer", to: "a")
        _ = await backup.run()
        let service = try RestoreService(backup.location())
        let plan = try await service.plan(.state(run), to: .folder(new(backup)))
        #expect(plan.gone.map(\.path) == [path("a")])
        #expect(plan.total.files == 1)
        let report = await service.restore(plan)
        #expect(report.problems == [.init(path: path("S/a"), reason: .removedFromBackup)])
        #expect(try backup.contents(of: new(backup).appending(path: "S")) == ["b": "file same"])
    }

    // MARK: Packages

    private func package() async throws -> (BackupFixture, Catalog.Run.ID) {
        let backup = try BackupFixture(.versioned)
        for name in ["TXT.rtf", "image", "sub/more"] { try backup.write("\(name), old", to: "docs/Note.rtfd/\(name)") }
        return (backup, try #require(await backup.run().run))
    }

    @Test func aPackageIsReplacedAsAWhole() async throws {
        let (backup, run) = try await package()
        try backup.write("newer text", to: "docs/Note.rtfd/TXT.rtf")
        try backup.remove("docs/Note.rtfd/image")
        let service = try RestoreService(backup.location())
        // One file stands for the package it is in.
        let plan = try await service.plan(.item(path("docs/Note.rtfd/TXT.rtf"), source: 1, run: run), to: original(backup))
        #expect(plan.conflicts.count == 1 && plan.conflicts[0].isPackage && plan.conflicts[0].canBeReplaced)
        let old = ["Note.rtfd": "folder", "Note.rtfd/TXT.rtf": "file TXT.rtf, old", "Note.rtfd/image": "file image, old",
                   "Note.rtfd/sub": "folder", "Note.rtfd/sub/more": "file sub/more, old"]
        let report = await service.restore(plan, choices: .init(others: .replace))
        requireSuccess(report)
        #expect(report.keptPackages.isEmpty)
        #expect(try backup.contents(of: backup.source.appending(path: "docs")) == old)
        #expect(try await restore(backup, .state(run), to: original(backup), .init(others: .replace)).identical == 1)

        // Files the backup does not know survive, but not in the middle of the restored package.
        try backup.write("never backed up", to: "docs/Note.rtfd/extra")
        try backup.write("newer text", to: "docs/Note.rtfd/TXT.rtf")
        let kept = try await restore(backup, .state(run), to: original(backup), .init(others: .replace))
        requireSuccess(kept)
        #expect(kept.keptPackages.map(\.lastPathComponent) == ["Note (previous).rtfd"])
        let found = try backup.contents(of: backup.source.appending(path: "docs"))
        #expect(found.filter { $0.key.hasPrefix("Note.rtfd") } == old)
        #expect(found["Note (previous).rtfd/extra"] == "file never backed up")
        #expect(found["Note (previous).rtfd/TXT.rtf"] == "file newer text")
    }

    @Test func anIncompletePackageReplacesNothing() async throws {
        let (backup, run) = try await package()
        try backup.write("newer text", to: "docs/Note.rtfd/TXT.rtf")
        try files.removeItem(at: copy(backup, "docs/Note.rtfd/image"))
        let now = try backup.contents(of: backup.source)
        let report = try await restore(backup, .state(run), to: original(backup), .init(others: .replace))
        #expect(report.problems == [
            .init(path: path("S/docs/Note.rtfd"), reason: .incompletePackage), .init(path: path("S/docs/Note.rtfd/image"), reason: .missing),
        ])
        #expect(try backup.contents(of: backup.source) == now)
        // In a new place, a part is better than nothing.
        let part = try await restore(backup, .state(run), to: .folder(new(backup)))
        #expect(part.problems.map(\.reason) == [.missing])
        #expect(try backup.contents(of: new(backup))["S/docs/Note.rtfd/TXT.rtf"] == "file TXT.rtf, old")
    }

    // MARK: Hostile backups and folders

    @Test func linksInTheTargetLeadNowhere() async throws {
        let backup = try BackupFixture(.versioned)
        for name in ["sub/file", "a/b/c"] { try backup.write("backed up", to: name) }
        let run = try #require(await backup.run().run)
        let outside = backup.root.appending(path: "outside")
        try files.createDirectory(at: outside.appending(path: "b"), withIntermediateDirectories: true)
        try Data("precious".utf8).write(to: outside.appending(path: "file"))
        let before = try backup.contents(of: outside)
        for name in ["sub", "a"] {
            try backup.remove(name)
            symlink(outside.path, backup.source.appending(path: name).path)
        }

        let skipped = try await restore(backup, .state(run), to: original(backup))
        #expect(skipped.skipped.count == 2)
        #expect(try backup.contents(of: outside) == before)
        _ = try await restore(backup, .item(path("a/b/c"), source: 1, run: run), to: original(backup), .init(others: .keepBoth))
        #expect(try backup.contents(of: backup.source)["a (restored)/b/c"] == "file backed up")
        // Replaces the links themselves.
        requireSuccess(try await restore(backup, .state(run), to: original(backup), .init(others: .replace)))
        #expect(try backup.contents(of: backup.source)["sub/file"] == "file backed up")
        #expect(try backup.contents(of: outside) == before)
    }

    /// Slips in a link after the plan was made.
    @Test func aLinkThatAppearsLaterLeadsNowhereEither() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("backed up", to: "sub/file")
        let run = try #require(await backup.run().run)
        let outside = backup.root.appending(path: "outside")
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        try backup.remove("sub/file")
        let service = try RestoreService(backup.location())
        let plan = try await service.plan(.state(run), to: original(backup))
        try backup.remove("sub")
        symlink(outside.path, backup.source.appending(path: "sub").path)
        let report = await service.restore(plan, choices: .init(others: .replace))
        #expect(!report.problems.isEmpty)
        #expect(try backup.contents(of: outside).isEmpty)
    }

    @Test(arguments: ["../evil", "/tmp/evil", "x/../../evil", "."]) func aPathThatLeadsOutIsRefused(_ name: String) async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("contents", to: "file")
        let run = try #require(await backup.run().run)
        try SQLiteConnection(at: backup.location().catalogFile).run("UPDATE entry SET name = ?", [Array(name.utf8)])
        await #expect(throws: CatalogError.damaged("entry 1")) { try await restore(backup, .state(run), to: .folder(new(backup))) }
        #expect(try !files.contentsOfDirectory(atPath: backup.root.path).contains("evil"))
        #expect(!files.fileExists(atPath: new(backup).path))
    }

    /// A state in which a file is below a link cannot come from Glider.
    @Test(arguments: ["link", "Trap.rtfd/link"]) func aRestoredLinkIsNeverFollowed(_ link: String) async throws {
        let backup = try BackupFixture(.versioned)
        let outside = backup.root.appending(path: "outside")
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        try backup.write("evil", to: "evil")
        try files.createDirectory(at: backup.source.appending(path: "Trap.rtfd"), withIntermediateDirectories: true)
        symlink(outside.path, backup.source.appending(path: link).path)
        let run = try #require(await backup.run().run)
        try SQLiteConnection(at: backup.location().catalogFile)
            .run("UPDATE entry SET parent = ? WHERE name = CAST('evil' AS BLOB)", [Array(link.utf8)])
        // The copy itself is readable and undamaged, so only the target can stop it.
        try files.removeItem(at: copy(backup, link))
        try files.createDirectory(at: copy(backup, link), withIntermediateDirectories: true)
        try files.moveItem(at: copy(backup, "evil"), to: copy(backup, link + "/evil"))
        let report = try await restore(backup, .state(run), to: .folder(new(backup)))
        #expect(!report.problems.contains { $0.reason == .missing || $0.reason == .damaged })
        #expect(!report.problems.isEmpty)
        #expect(try backup.contents(of: outside).isEmpty)
    }

    // MARK: Next to a backup

    /// A backup moves the old version away while someone restores it.
    @Test func aCopyThatIsMovingIsFound() async throws {
        let backup = try BackupFixture(.versioned)
        try backup.write("old", to: "file")
        let run = try #require(await backup.run().run)
        try backup.write("newer", to: "file")
        let (points, continuation) = AsyncStream<Void>.makeStream()
        let go = DispatchSemaphore(value: 0)
        let backingUp = Task {
            await backup.run { point in
                guard case .published = point else { return }
                continuation.yield()
                go.wait()
            }
        }
        for await _ in points { break }
        requireSuccess(try await restore(backup, .state(run), to: .folder(new(backup))))
        #expect(try backup.contents(of: new(backup)) == ["S": "folder", "S/file": "file old"])
        go.signal()
        #expect(await backingUp.value.status == .complete)
        try await backup.requireConsistency()
    }

    @Test func aStoppedRestoreLeavesOnlyWholeFiles() async throws {
        let backup = try BackupFixture(.versioned)
        for index in 0..<20 { try backup.write(String(repeating: "\(index)", count: 1_000), to: "folder/\(index)") }
        let run = try #require(await backup.run().run)
        let service = try RestoreService(backup.location())
        let plan = try await service.plan(.state(run), to: .folder(new(backup)))
        service.pause()
        let task = Task { await service.restore(plan) }
        for await progress in service.progress where progress.filesTotal != nil { break }
        task.cancel()
        let report = await task.value
        #expect(report.wasCanceled)
        #expect(report.failure == nil)
        let state = try backup.contents(of: backup.source)
        for (name, value) in try backup.contents(of: new(backup)) where value != "folder" { #expect(state[String(name.dropFirst(2))] == value) }
    }
}
