import Foundation
import Testing
@testable import GliderEngine

@Suite struct ChangePlannerTests {
    private typealias Reason = ChangePlan.OutOfScope.Reason

    // MARK: Helpers

    private func path(_ text: String) -> RelativePath { try! RelativePath(text) }

    private func facts(
        _ kind: FileKind = .file, size: Int64 = 10, modified: Int64 = 1, touched: Int64 = 1, inode: UInt64 = 1,
        mode: UInt16 = 0o644, offloaded: Bool = false
    ) -> FileFacts {
        FileFacts(
            kind: kind, size: size, modifiedNanoseconds: modified, statusChangedNanoseconds: touched,
            inode: inode, mode: mode, isOffloaded: offloaded)
    }

    /// A path that ends with a slash is a folder.
    private func parse(_ text: String) -> (path: RelativePath, kind: FileKind) {
        text.hasSuffix("/") ? (path(String(text.dropLast())), .folder) : (path(text), .file)
    }

    private func entry(_ text: String, ended: Bool = false, _ facts: FileFacts? = nil) -> Catalog.Entry {
        let (path, kind) = parse(text)
        return Catalog.Entry(
            id: 1, sourceID: 1, version: Catalog.Version(path: path, facts: facts ?? self.facts(kind)),
            firstRun: 1, endRun: ended ? 2 : nil, location: .current)
    }

    private func found(_ texts: String..., facts: FileFacts? = nil) -> [ScanEvent] {
        texts.map { text in
            let (path, kind) = parse(text)
            return .entry(ScannedEntry(path: self.path("S/\(path)"), facts: facts ?? self.facts(kind)))
        }
    }

    private func known(_ open: [Catalog.Entry], retained: [Catalog.Entry] = [], rootID: String? = "R") -> KnownSource {
        KnownSource(
            name: path("S"), volumeID: "V", rootID: rootID,
            registered: Catalog.Source(id: 1, folderName: "S", volumeID: "V", rootID: "R"), open: open, retained: retained)
    }

    private var root: ScanEvent { .entry(ScannedEntry(path: path("S"), facts: facts(.folder))) }

    /// Plans one source. The events of the source itself and of the end are added.
    private func plan(
        _ source: KnownSource, _ events: [ScanEvent], rules: [Rule.Kind] = [], exceptions: [String] = [],
        cloudMode: CloudMode = .saveSpace, isComplete: Bool = true
    ) -> ChangePlan.Source {
        let matcher = RuleMatcher(rules: rules.map { Rule(kind: $0) }, exceptions: exceptions.map(path))
        var planner = ChangePlanner(sources: [source], matcher: matcher, cloudMode: cloudMode)
        for event in [root] + events + [.finished(isComplete: isComplete)] { planner.add(event) }
        return planner.finish().sources[0]
    }

    private func names(_ entries: [Catalog.Entry]) -> [String] { entries.map(\.path.description) }
    private func names(_ items: [ChangePlan.Item]) -> [String] { items.map(\.path.description) }
    private func kept(_ plan: ChangePlan.Source) -> [String: Reason] {
        Dictionary(uniqueKeysWithValues: plan.outOfScope.map { ($0.entry.path.description, $0.reason) })
    }
    private func blocked(_ plan: ChangePlan.Source) -> [String: ChangePlan.Blocked.Reason] {
        Dictionary(uniqueKeysWithValues: plan.blocked.map { ($0.item.path.description, $0.reason) })
    }

    // MARK: Detecting changes

    @Test func detectsChangesOfFiles() {
        let cases: [(FileFacts, ChangePlan.Item.Change?)] = [
            (facts(), nil),
            (facts(size: 11), .changed),
            (facts(modified: 2_000), .changed),
            (facts(size: 11, offloaded: true), .changed),
            (facts(touched: 2, inode: 2, offloaded: true), nil),
            (facts(inode: 2), .verifyAtSource),
            (facts(touched: 2), .verifyAtSource),
            (facts(touched: 2, mode: 0o600), .verifyAtSource),
        ]
        for (now, expected) in cases {
            let plan = plan(known([entry("a")]), found("a", facts: now))
            #expect(plan.items.first?.change == expected, "\(now)")
            #expect(plan.summary.unchanged.files == (expected == nil ? 1 : 0))
            #expect(plan.deletions.isEmpty)
        }
    }

    @Test func toleratesTheTimesThatICloudShifts() {
        let time: Int64 = 1_700_000_000_123_456_789
        // 80 and -57 were measured after downloading a file again.
        for shift: Int64 in [80, -57, 999, -999, 1_000, -1_000] {
            let isSame = abs(shift) < 1_000
            func change(_ now: FileFacts) -> ChangePlan.Item.Change? {
                plan(known([entry("a", facts(modified: time))]), found("a", facts: now)).items.first?.change
            }
            #expect(change(facts(modified: time + shift, touched: 2, offloaded: true)) == (isSame ? nil : .changed), "\(shift)")
            #expect(change(facts(modified: time + shift, touched: 2)) == (isSame ? .verifyAtSource : .changed), "\(shift)")
            #expect(change(facts(modified: time + shift)) == (isSame ? nil : .changed), "\(shift)")
            let folder = plan(known([entry("a/", facts(.folder, modified: time))]), found("a/", facts: facts(.folder, modified: time + shift)))
            #expect(folder.items.isEmpty == isSame, "\(shift)")
        }
        #expect(!FileFacts.isSameSourceTime(.min, .max))
    }

    @Test func downloadingOrReleasingAFileDoesNotChangeIt() {
        let time: Int64 = 1_700_000_000_123_456_789
        let offloaded = facts(modified: time, touched: 1, offloaded: true)
        for shift: Int64 in [80, -57] {
            let local = facts(modified: time + shift, touched: 2)
            #expect(local.isUnchanged(since: offloaded) && offloaded.isUnchanged(since: local))
        }
        #expect(!facts(modified: time + 1_000, touched: 2).isUnchanged(since: offloaded))
        #expect(!facts(size: 11, modified: time, touched: 2).isUnchanged(since: offloaded))
        #expect(!facts(modified: time, touched: 2, inode: 2).isUnchanged(since: offloaded))
        // Between two local looks, a new status change time still counts.
        #expect(!facts(modified: time, touched: 2).isUnchanged(since: facts(modified: time, touched: 1)))
    }

    @Test func foldersChangeWithTimeOrPermissionsOnly() {
        let cases: [(FileFacts, ChangePlan.Item.Change?)] = [
            (facts(.folder, size: 99, touched: 5, inode: 5), nil),
            (facts(.folder, modified: 2_000), .changed),
            (facts(.folder, mode: 0o700), .changed),
        ]
        for (now, expected) in cases {
            let plan = plan(known([entry("a/")]), found("a/", facts: now))
            #expect(plan.items.first?.change == expected)
            #expect(plan.extent.affected == 0)
        }
    }

    @Test func linksAreComparedLikeFiles() {
        let old = entry("a", facts(.link))
        #expect(plan(known([old]), found("a", facts: facts(.link))).items.isEmpty)
        #expect(plan(known([old]), found("a", facts: facts(.link, inode: 2))).items.first?.change == .verifyAtSource)
        let replaced = plan(known([old]), found("a"))
        #expect(replaced.items.first?.change == .kindChanged)
        #expect(replaced.items.first?.clearFirst.isEmpty == true)
        #expect(replaced.extent.kindChanges.files == 1)
    }

    @Test func offloadedFilesNeedADownloadOnlyIfNewOrChanged() {
        let offloaded = found("same", facts: facts(offloaded: true)) + found("changed", "new", facts: facts(size: 20, offloaded: true))
        let source = known([entry("same"), entry("changed")])
        let loading = plan(source, offloaded)
        #expect(names(loading.items.filter(\.needsDownload)) == ["changed", "new"])
        #expect(loading.summary.onlineOnly == .init(files: 2, bytes: 40))
        #expect(loading.summary.unchanged.files == 1)

        let local = plan(source, offloaded, cloudMode: .localOnly)
        #expect(local.items.isEmpty)
        #expect(local.deletions.isEmpty)
        #expect(local.skippedOnline.map(\.path) == [path("changed"), path("new")])
        #expect(local.summary.onlineOnly == .init(files: 2, bytes: 40))
        #expect(local.summary.new.count + local.summary.changed.count == 0)
    }

    @Test func folderThatBecameASkippedOnlineFileKeepsItsBackup() {
        let source = known([entry("a/"), entry("a/x")])
        let plan = plan(source, found("a", facts: facts(offloaded: true)), cloudMode: .localOnly)
        #expect(plan.deletions.isEmpty)
        #expect(kept(plan) == ["a/x": .onlineOnly])
    }

    // MARK: First run and numbers

    @Test func firstPreviewWorksWithoutACatalog() async throws {
        let source = try await KnownSource(name: path("S"), volumeID: nil, rootID: nil, in: Catalog(at: temporaryFile()))
        for source in [source, KnownSource(name: path("S"))] {
            let plan = plan(source, found("a/", "a/x", "b"))
            #expect(names(plan.items) == ["a", "a/x", "b"])
            #expect(plan.items.allSatisfy { $0.change == .new && $0.clearFirst.isEmpty })
            #expect(plan.summary.new == .init(files: 2, folders: 1, bytes: 20))
            #expect(plan.deletionBlock == nil)
        }
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "planner-\(UUID().uuidString).sqlite")
    }

    @Test func excludedContentsStayUnknown() {
        let plan = plan(known([]), [.skipped(path("S/node_modules"), .excluded), .skipped(path("S/pipe"), .specialFile)])
        #expect(plan.summary.excludedItems == 1)
        #expect(plan.summary.excludedBytes == nil)
        #expect(plan.skipped.count == 2)
    }

    @Test func countsWhatTheProtectionRulesNeed() {
        let open = (0..<10).map { entry("\($0)") } + [entry("d/"), entry("d/x"), entry("out/"), entry("out/x")]
        let events = found("0", "1", facts: facts(size: 5)) + found("2", facts: facts(.link)) + found("3", facts: facts(inode: 9))
            + found("4", "5", "6", "7", "8", "new") + [.skipped(path("S/out"), .excluded)]
        let plan = plan(known(open), events)
        #expect(plan.extent.previous == .init(files: 11, folders: 1, bytes: 110))
        #expect(plan.extent.replacements == .init(files: 2, bytes: 20))
        #expect(plan.extent.kindChanges == .init(files: 1, bytes: 10))
        #expect(plan.extent.removals == .init(files: 2, folders: 1, bytes: 20))
        #expect(plan.extent.affected == 6)
        #expect(plan.summary.toVerify.files == 1)
        #expect(plan.summary.changed == .init(files: 3, bytes: 10))
        #expect(plan.summary.removed.count == 3)
        #expect(plan.summary.outOfScope == .init(files: 1, folders: 1, bytes: 10))
    }

    @Test func sourcesAreKeptApartAndAddedUp() {
        var planner = ChangePlanner(
            sources: [known([entry("a")]), KnownSource(name: path("S2"))], matcher: RuleMatcher(rules: [], exceptions: []),
            cloudMode: .saveSpace)
        let other = ["S2", "S2/a"].map { ScanEvent.entry(ScannedEntry(path: path($0), facts: facts($0 == "S2" ? .folder : .file))) }
        for event in [root] + found("a") + other + [.finished(isComplete: true)] { planner.add(event) }
        let plan = planner.finish()
        #expect(plan.sources[0].items.isEmpty)
        #expect(names(plan.sources[1].items) == ["a"])
        #expect(plan.summary.new.files == 1)
        #expect(plan.summary.unchanged.files == 1)
    }

    // MARK: Deletions

    @Test func deletionsListContentsBeforeTheirFolder() {
        let plan = plan(known([entry("a/"), entry("a.txt"), entry("a/b/"), entry("a/b/c"), entry("stay")]), found("stay"))
        #expect(names(plan.deletions) == ["a/b/c", "a/b", "a.txt", "a"])
        #expect(plan.deletionBlock == nil)
    }

    @Test func nothingIsDeletedWithoutATrustworthyScan() {
        let open = [entry("a"), entry("b")]
        let unreadable = ScanEvent.unreadable(path("S/x"), errno: 13)
        let cases: [(ChangePlan.Source, ChangePlan.DeletionBlock)] = [
            (plan(known(open), found("a"), isComplete: false), .incompleteScan),
            (plan(known(open), found("a") + [unreadable]), .incompleteScan),
            (plan(known(open), []), .sourceEmpty),
            (plan(known(open, rootID: "other"), found("a")), .sourceReplaced),
            (plan(known(open, rootID: nil), found("a")), .sourceReplaced),
        ]
        for (plan, block) in cases {
            #expect(plan.deletionBlock == block)
            #expect(plan.deletions.isEmpty)
            #expect(plan.extent.affected == 0)
            #expect(names(plan.unconfirmed).contains("b"))
        }
    }

    @Test func missingSourceAndCanceledScanDeleteNothing() {
        for events in [[.unreadable(path("S"), errno: ENOENT), .finished(isComplete: false)], [root], []] as [[ScanEvent]] {
            var planner = ChangePlanner(
                sources: [known([entry("a")])], matcher: RuleMatcher(rules: [], exceptions: []), cloudMode: .saveSpace)
            for event in events { planner.add(event) }
            let plan = planner.finish()
            #expect(!plan.isComplete)
            #expect(plan.sources[0].deletions.isEmpty)
            #expect(names(plan.sources[0].unconfirmed) == ["a"])
        }
    }

    @Test func newFilesContinueWhenTheScanIsIncomplete() {
        let plan = plan(known([entry("a"), entry("b")]), found("a", facts: facts(size: 5)) + found("new"), isComplete: false)
        #expect(names(plan.items) == ["a", "new"])
    }

    // MARK: Scope

    @Test func skippedPathsAreNotDeletions() {
        let reasons: [SkipReason] = [.excluded, .otherVolume, .specialFile, .loop]
        for reason in reasons {
            let plan = plan(known([entry("a/"), entry("a/x"), entry("ab")]), [.skipped(path("S/a"), reason)] + found("new"))
            #expect(kept(plan) == ["a": .skipped(reason), "a/x": .skipped(reason)])
            #expect(names(plan.deletions) == ["ab"])
        }
    }

    @Test func excludedPathsThatAreGoneAreNotDeletions() {
        let open = [entry("p/"), entry("p/node_modules/"), entry("p/node_modules/x"), entry("p/src"), entry("q/"), entry("q/y")]
        let plan = plan(known(open), found("other"), rules: [.folderName("node_modules")])
        #expect(kept(plan) == [
            "p": .holdsOthers, "p/node_modules": .skipped(.excluded), "p/node_modules/x": .skipped(.excluded),
        ])
        #expect(names(plan.deletions) == ["q/y", "q", "p/src"])
    }

    @Test func exceptionsInExcludedFoldersCanBeDeleted() {
        let open = [entry("m/"), entry("m/keep/"), entry("m/keep/x"), entry("m/other")]
        let plan = plan(known(open), found("m/", "m/keep/") + [.skipped(path("S/m/other"), .excluded)], rules: [.folderName("m")], exceptions: ["S/m/keep"])
        #expect(names(plan.deletions) == ["m/keep/x"])
        #expect(kept(plan) == ["m/other": .skipped(.excluded)])
    }

    // MARK: Changes of kind

    @Test func fileBecomesFolder() {
        let plan = plan(known([entry("a")]), found("a/", "a/x"))
        #expect(names(plan.items) == ["a", "a/x"])
        #expect(plan.items.map(\.change) == [.kindChanged, .new])
        #expect(names(plan.items[0].clearFirst) == ["a"])
        #expect(plan.deletions.isEmpty)
        #expect(plan.extent.kindChanges.count == 1)
        #expect(plan.extent.removals.count == 0)
    }

    @Test func folderBecomesFile() {
        let plan = plan(known([entry("a/"), entry("a/b/"), entry("a/b/c"), entry("a.txt")]), found("a", "a.txt"))
        #expect(names(plan.items) == ["a"])
        #expect(names(plan.items[0].clearFirst) == ["a/b/c", "a/b", "a"])
        #expect(plan.deletions.isEmpty)
        #expect(plan.extent.kindChanges.count == 1)
        #expect(plan.extent.removals == .init(files: 1, folders: 1, bytes: 10))
        #expect(plan.summary.removed.count == 2)
    }

    @Test func changeOfKindWaitsForACompleteScan() {
        let plan = plan(known([entry("a"), entry("b/"), entry("b/x")]), found("a/", "a/d/", "a/d/x", "b", "c"), isComplete: false)
        #expect(names(plan.items) == ["c"])
        #expect(blocked(plan) == [
            "a": .needsDeletion(.incompleteScan), "a/d": .insideBlockedFolder, "a/d/x": .insideBlockedFolder,
            "b": .needsDeletion(.incompleteScan),
        ])
        #expect(plan.extent.affected == 0)
        #expect(plan.summary.blocked.count == 4)
    }

    @Test func excludedContentsAreNotClearedForAFile() {
        let open = [entry("a/"), entry("a/node_modules/"), entry("a/node_modules/x"), entry("a/y")]
        let plan = plan(known(open), found("a"), rules: [.folderName("node_modules")])
        #expect(plan.items.isEmpty)
        #expect(blocked(plan) == ["a": .outOfScopeInTheWay])
        #expect(names(plan.deletions) == ["a/y"])
        #expect(kept(plan).count == 2)
    }

    // MARK: Retained copies of incremental backups

    @Test func retainedCopiesAreNotDeletedAgain() {
        let plan = plan(known([entry("a")], retained: [entry("old", ended: true)]), found("a"))
        #expect(plan.deletions.isEmpty)
        #expect(plan.extent.affected == 0)
    }

    @Test func reappearingFileIsNewAndReplacesTheRetainedCopy() {
        let plan = plan(known([], retained: [entry("a", ended: true)]), found("a"))
        #expect(plan.items.first?.change == .new)
        #expect(plan.items.first?.previous?.endRun == 2)
        #expect(plan.items.first?.clearFirst.isEmpty == true)
        #expect(plan.extent.replacements.files == 1)
        #expect(plan.summary.removed.count == 0)
    }

    @Test func retainedCopiesMakeRoomForAnotherKind() {
        let retained = [entry("a/", ended: true), entry("a/x", ended: true), entry("b", ended: true)]
        let plan = plan(known([], retained: retained), found("a", "b/", "b/y"))
        #expect(names(plan.items) == ["a", "b", "b/y"])
        #expect(names(plan.items[0].clearFirst) == ["a/x", "a"])
        #expect(names(plan.items[1].clearFirst) == ["b"])
        #expect(plan.items.allSatisfy { $0.change == .new })
        #expect(plan.extent.affected == 3)
    }

    // MARK: Names the destination may treat as equal

    @Test(arguments: [("Read.me", "read.ME"), ("caf\u{E9}", "cafe\u{301}"), ("\u{3A3}", "\u{3C2}"), ("Masse", "Ma\u{DF}e")])
    func namesThatOnlyDifferInSpelling(first: String, second: String) {
        let bothNew = plan(known([]), found(first, second))
        #expect(bothNew.items.map(\.path) == [path(first)])
        #expect(bothNew.blocked.map(\.reason) == [.sameName(as: path(first))])

        // The one that is backed up already keeps its place, whatever the order of the scan.
        let oneKnown = plan(known([entry(second)]), found(first, second))
        #expect(oneKnown.items.isEmpty)
        #expect(oneKnown.blocked.map(\.reason) == [.sameName(as: path(second))])
        #expect(oneKnown.deletions.isEmpty)

        // Publishing first and deleting afterwards would delete the new file.
        let renamed = plan(known([entry(first)]), found(second))
        #expect(renamed.items.first?.clearFirst.map(\.path) == [path(first)])
        #expect(renamed.deletions.isEmpty)
        #expect(renamed.summary.removed.files == 1)
        #expect(renamed.extent.removals.files == 1)

        let unsure = plan(known([entry(first)]), found(second), isComplete: false)
        #expect(unsure.blocked.map(\.reason) == [.needsDeletion(.incompleteScan)])
    }

    @Test func collidingFolderTakesItsContentsAlong() {
        let plan = plan(known([]), found("A/", "A/x", "a/", "a/y"))
        #expect(names(plan.items) == ["A", "A/x"])
        #expect(blocked(plan) == ["a": .sameName(as: path("A")), "a/y": .insideBlockedFolder])
    }

    @Test func renamedFolderIsClearedOnceAndAsAWhole() {
        let plan = plan(known([entry("Pics/"), entry("Pics/x"), entry("Pics/gone")]), found("pics/", "pics/x"))
        #expect(names(plan.items) == ["pics", "pics/x"])
        #expect(names(plan.items[0].clearFirst) == ["Pics/x", "Pics/gone", "Pics"])
        #expect(plan.items[1].clearFirst.isEmpty)
        #expect(plan.deletions.isEmpty)
    }

    // MARK: Together with scanner and catalog

    @Test func worksWithTheRealScannerAndCatalog() async throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "planner-\(UUID().uuidString)")
        let folder = base.appending(path: "source")
        try FileManager.default.createDirectory(at: folder.appending(path: "a"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for name in ["a/x", "a/y"] { try Data("1".utf8).write(to: folder.appending(path: name)) }

        let catalog = try Catalog(at: base.appending(path: "catalog.sqlite"))
        let matcher = RuleMatcher(rules: [], exceptions: [])
        func plan() async throws -> ChangePlan {
            let known = try await KnownSource(name: path("S"), volumeID: "V", rootID: "R", in: catalog)
            let events = SourceScanner(sources: [ScanSource(name: path("S"), url: folder)], matcher: matcher).scan()
            return await ChangePlanner.plan(events, sources: [known], matcher: matcher, cloudMode: .saveSpace)
        }

        let first = try await plan()
        #expect(first.isComplete)
        #expect(Set(names(first.sources[0].items)) == ["a", "a/x", "a/y"])
        #expect(try await catalog.sources().isEmpty)

        let source = try await catalog.registerSource(folderName: "S", volumeID: "V", rootID: "R").id
        let run = try await catalog.beginRun().id
        let changes = first.sources[0].items.map { item in
            Catalog.Change.added(.init(path: item.path, facts: item.facts, sha256: item.facts.kind == .file ? Array(repeating: 1, count: 32) : nil))
        }
        try await catalog.record(changes, source: source, run: run)
        try await catalog.finishRun(run, status: .complete)
        let second = try await plan()
        #expect(second.sources[0].items.isEmpty)
        #expect(second.summary.unchanged.count == 3)

        try FileManager.default.removeItem(at: folder.appending(path: "a/y"))
        #expect(names(try await plan().sources[0].deletions) == ["a/y"])
    }

    /// A renamed folder sends every entry through the slowest path. Quadratic work would hit the limit.
    @Test(.timeLimit(.minutes(1))) func manyEntriesAreNotAProblem() {
        let old = (0..<30_000).map { entry("Old/\($0 / 100)/\($0)") }
        let folders = [entry("Old/")] + (0..<300).map { entry("Old/\($0)/") }
        let events = found("old/") + (0..<300).flatMap { folder in
            found("old/\(folder)/") + (0..<100).flatMap { found("old/\(folder)/\(folder * 100 + $0)") }
        }
        let plan = plan(known(folders + old), events)
        #expect(plan.items.count == 30_301)
        #expect(plan.items.first?.clearFirst.count == 30_301)
        #expect(plan.deletions.isEmpty)
    }
}
