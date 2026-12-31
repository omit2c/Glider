import Foundation
@testable import GliderEngine
import Synchronization
import Testing
@testable import GliderState

/// A source, a destination and Glider's own files in a temporary folder.
@MainActor final class AppFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "state-\(UUID().uuidString)")
    var source: URL { root.appending(path: "Documents") }
    var destination: URL { root.appending(path: "nas") }
    let app: AppModel
    let photos: FakePhotoLibrary

    init() throws {
        setenv("GLIDER_NO_FLUSH", "1", 1)
        photos = try FakePhotoLibrary(file: root.appending(path: "photos.json"))
        app = AppModel(folder: root.appending(path: "support"), photos: photos)
        for name in ["Documents", "nas"] { try FileManager.default.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true) }
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ text: String, to name: String) throws {
        let url = source.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func remove(_ name: String) throws { try FileManager.default.removeItem(at: source.appending(path: name)) }

    func draft(_ strategy: Strategy = .versioned) throws -> PresetDraft {
        var draft = PresetDraft()
        draft.preset.name = "Work"
        draft.preset.strategy = strategy
        try draft.addSource(source)
        try draft.setDestination(destination)
        return draft
    }

    func addPreset(_ strategy: Strategy = .versioned) throws -> PresetModel { try app.save(draft(strategy).result(besides: [])) }

    func backUp(_ model: PresetModel, approvals: [RelativePath: Approval] = [:]) async {
        app.startBackup(model, approvals: approvals)
        await wait(model)
    }

    func wait(_ model: PresetModel) async {
        while model.isBusy { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func current(_ model: PresetModel) throws -> [String] {
        let folder = destination.appending(path: model.preset.destinationSubfolder!).appending(path: "Current/Documents")
        return try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
    }
}

func path(_ text: String) -> RelativePath { try! RelativePath(text) }

@Suite(.timeLimit(.minutes(2))) @MainActor struct AppModelTests {
    @Test func findsPresetFilesBeforeLoading() throws {
        let fixture = try AppFixture()
        let folder = fixture.root.appending(path: "support")
        let unopened = AppModel(folder: folder)
        let presets = folder.appending(path: "Presets")
        #expect(!unopened.hasPresetFiles)

        try FileManager.default.createDirectory(at: presets, withIntermediateDirectories: true)
        try Data().write(to: presets.appending(path: ".DS_Store"))
        #expect(!unopened.hasPresetFiles)

        let broken = presets.appending(path: "broken.json")
        try Data().write(to: broken)
        #expect(unopened.hasPresetFiles)

        try FileManager.default.removeItem(at: broken)
        _ = try fixture.addPreset()
        #expect(unopened.hasPresetFiles)
        #expect(unopened.presets.isEmpty)
    }

    @Test func assumesThereArePresetsIfTheDirectoryCannotBeRead() throws {
        let fixture = try AppFixture()
        let folder = fixture.root.appending(path: "support")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "Presets"))
        #expect(AppModel(folder: folder).hasPresetFiles)
    }

    @Test func aBackupUpdatesEverythingThatIsShown() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        #expect(model.status == .neverRun)
        app.startBackup(model)
        #expect(model.isBusy && app.isWorking)
        app.startBackup(model)   // has no effect
        await fixture.wait(model)
        #expect(model.status == .complete && model.failure == nil)
        #expect(model.report?.copied.files == 1)
        #expect(model.runs.count == 1 && model.lastComplete?.id == model.runs[0].id)
        #expect(try fixture.current(model) == ["a.txt"])

        // A new start knows the same.
        let again = AppModel(folder: fixture.root.appending(path: "support"))
        await again.load()
        #expect(again.presets.map(\.preset) == [model.preset])
        #expect(again.presets[0].status == .complete && again.presets[0].lastComplete?.id == model.lastComplete?.id)
        #expect(again.presets[0].attempt == model.attempt)
    }

    @Test func presetsBackUpOneAfterTheOther() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        let first = try fixture.addPreset(), second = try app.duplicate(first, name: "Copy"), third = try app.duplicate(first, name: "Third")
        app.startBackup(first)
        app.startBackup(second)
        app.startBackup(third)
        #expect(first.job != nil && second.isQueued && third.isQueued)
        app.stop(third)
        #expect(!third.isBusy)
        await fixture.wait(first)
        await fixture.wait(second)
        #expect(first.status == .complete && second.status == .complete && third.status == .neverRun)
        #expect(first.preset.backupSetID != second.preset.backupSetID)
    }

    /// An update restarts Glider only then.
    @Test func idleComesAfterTheLastBackupInTheQueue() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        let first = try fixture.addPreset(), second = try app.duplicate(first, name: "Copy")
        await app.idle()
        app.startBackup(first)
        app.startBackup(second)
        await app.idle()
        #expect(!app.isWorking && first.status == .complete && second.status == .complete)
    }

    /// Photos can take an hour to give space back, and until then nobody uses the destination.
    @Test func waitingForSpaceDoesNotHoldUpOthers() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        let photos = try fixture.addPreset(), other = try app.duplicate(photos, name: "Other")
        let job = Job(.backup, sleep: SleepPolicy())
        photos.job = job
        app.running = [photos]
        job.phaseChanged = { app.startNext() }
        app.startBackup(other)
        #expect(other.isQueued)
        var progress = RunProgress()
        progress.phase = .waitingForSpace
        job.update(progress)
        #expect(job.bottleneck == .space && other.job != nil)
        await fixture.wait(other)
        #expect(other.status == .complete)
        progress.phase = .waitingForICloud
        job.update(progress)
        #expect(job.bottleneck == .iCloud)
        // A large file on its way is no reason to say that somebody waits, unless its app is closed.
        progress.phase = .copying
        progress.downloadsRunning = 1
        job.update(progress)
        #expect(job.bottleneck == .download)
        progress.closedApp = ClosedApp(service: .oneDrive, since: .now)
        job.update(progress)
        #expect(job.bottleneck == .iCloud)
    }

    @Test func aDestinationThatIsAwayDoesNotHoldUpOthers() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        let away = try fixture.addPreset(), same = try app.duplicate(away, name: "Same"), other = try app.duplicate(away, name: "Other")
        // A long backup to a server.
        for model in [away, same] {
            model.preset.destination.lastKnownPath = "/Volumes/server"
            model.preset.destinationVolume = .network(share: "server")
        }
        let job = Job(.backup, sleep: SleepPolicy())
        away.job = job
        app.running = [away]
        job.phaseChanged = { app.startNext() }
        app.startBackup(same)
        app.startBackup(other)
        #expect(same.isQueued && other.isQueued)
        var progress = RunProgress()
        progress.phase = .waitingForDestination
        job.update(progress)
        #expect(same.isQueued && other.job != nil)
        await fixture.wait(other)
        #expect(other.status == .complete && same.isQueued)
        app.stop(same)
    }

    @Test func aStoppedBackupSaysSo() async throws {
        let fixture = try AppFixture()
        for number in 0..<200 { try fixture.write("file \(number)", to: "\(number).txt") }
        let model = try fixture.addPreset()
        fixture.app.startBackup(model)
        await fixture.app.stopAll()
        #expect(!model.isBusy && model.status == .stopped)
        await fixture.backUp(model)
        #expect(model.status == .complete)
    }

    @Test func aFailureStaysVisibleAfterARestart() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        try FileManager.default.moveItem(at: fixture.destination, to: fixture.root.appending(path: "gone"))
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        // The bookmark follows the folder that was moved, so only a removed one fails.
        try FileManager.default.removeItem(at: fixture.root.appending(path: "gone"))
        await fixture.backUp(model)
        #expect(model.status == .failed && model.failure != nil)
        let again = AppModel(folder: fixture.root.appending(path: "support"))
        await again.load()
        #expect(again.presets[0].status == .failed && again.presets[0].attempt?.message != nil)
    }

    @Test func manyDeletionsWaitForTheUser() async throws {
        let fixture = try AppFixture()
        for number in 0..<30 { try fixture.write("file \(number)", to: "\(number).txt") }
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        for number in 0..<25 { try fixture.remove("\(number).txt") }
        try fixture.write("new", to: "new.txt")
        await fixture.backUp(model)
        #expect(model.status == .needsAttention)
        #expect(try fixture.current(model).count == 31)
        let hold = try #require(model.holds.first)
        guard case .manyChanges(let extent) = hold.reason else { Issue.record("\(hold)"); return }
        #expect(extent.removals.files == 25)

        let preview = PreviewModel(model, in: fixture.app, approving: hold)
        preview.start()
        await preview.finish()
        #expect(preview.result?.holds == [] && preview.result?.counts[.removed] == 25)
        preview.backUpNow()
        await fixture.wait(model)
        #expect(try model.status == .complete && fixture.current(model).count == 6)
    }

    @Test func anEmptySourceNeedsTwoConfirmations() async throws {
        let fixture = try AppFixture()
        for number in 0..<30 { try fixture.write("file \(number)", to: "\(number).txt") }
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        for number in 0..<30 { try fixture.remove("\(number).txt") }
        await fixture.backUp(model)
        #expect(model.holds.map(\.reason) == [.emptySource] && model.status == .needsAttention)
        let preview = PreviewModel(model, in: fixture.app, approving: model.holds[0])
        preview.start()
        await preview.finish()
        guard case .manyChanges? = preview.result?.holds.first?.reason else { Issue.record("\(preview.result as Any)"); return }
        preview.approve(preview.result!.holds[0])
        preview.start()
        await preview.finish()
        #expect(preview.result?.holds == [])
        preview.backUpNow()
        await fixture.wait(model)
        #expect(try fixture.current(model).isEmpty)
    }

    @Test func aPreviewChangesNothing() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        try fixture.write("x", to: "node_modules/x")
        let model = try fixture.addPreset()
        fixture.app.exclude(path("Documents/node_modules"), in: model)
        let preview = PreviewModel(model, in: fixture.app)
        preview.start()
        await preview.finish()
        #expect(preview.progress.itemsFound == 2)
        #expect(preview.result?.rows[.new]?.map(\.path) == [path("Documents/a.txt")])
        #expect(preview.result?.rows[.excluded]?.map(\.path) == [path("Documents/node_modules")])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        #expect(!model.hasBackup)
    }

    @Test func suggestionsGoOnceTheyAreDecided() async throws {
        let fixture = try AppFixture()
        for name in ["one", "two"] { for number in 0..<3 { try fixture.write("x", to: "\(name)/node_modules/\(number)") } }
        let model = try fixture.addPreset()
        fixture.app.change(model) { $0.suggestions.files = 3 }
        await fixture.backUp(model)
        #expect(model.suggestions.map(\.path).sorted() == [path("Documents/one/node_modules"), path("Documents/two/node_modules")])
        fixture.app.exclude(path("Documents/one/node_modules"), in: model)
        fixture.app.ignore(model.suggestions[0], in: model)
        #expect(model.suggestions.isEmpty)
        // The copies stay until the user removes them.
        await fixture.backUp(model)
        #expect(try model.status == .complete && fixture.current(model).contains("one/node_modules/0"))
        let plan = try await fixture.app.planCleanup(fixture.app.excludedFiles(of: model), of: model)
        #expect(plan.total.files == 3)
        fixture.app.startCleanup(plan, of: model)
        await fixture.wait(model)
        #expect(model.cleanupReport?.removed.files == 3)
        #expect(try !fixture.current(model).contains("one/node_modules/0"))
    }

    @Test func anAcceptedOmissionMakesTheBackupComplete() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        try fixture.write("secret", to: "locked.txt")
        chmod(fixture.source.appending(path: "locked.txt").path, 0)
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        #expect(model.status == .needsAttention && model.omissions.map(\.path) == [path("Documents/locked.txt")])
        fixture.app.accept(model.omissions[0], in: model)
        #expect(model.status == .complete)
        await fixture.backUp(model)
        #expect(model.attempt?.outcome == .complete && model.openOmissions.isEmpty)
    }

    @Test func aCheckFindsADamagedCopy() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        try Data("two".utf8).write(to: fixture.destination.appending(path: model.preset.destinationSubfolder! + "/Current/Documents/a.txt"))
        fixture.app.startCheck(of: model)
        await fixture.wait(model)
        #expect(model.integrityReport?.problems.map(\.path) == [path("Documents/a.txt")])
    }

    @Test func theHistoryKnowsWhatABackupHasChanged() async throws {
        let fixture = try AppFixture()
        for name in ["a.txt", "b.txt"] { try fixture.write("one", to: name) }
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        try fixture.write("newer", to: "a.txt")
        try fixture.remove("b.txt")
        try fixture.write("secret", to: "locked.txt")
        chmod(fixture.source.appending(path: "locked.txt").path, 0)
        await fixture.backUp(model)
        let details = RunDetails(model.runs[0], of: model, in: fixture.app)
        await details.load()
        let result = try #require(details.result)
        #expect(result.counts == [.changed: 1, .deleted: 1, .missing: 1])
        #expect(result.rows[.changed]?.map(\.path) == [path("Documents/a.txt")] && result.rows[.changed]?.first?.size == 5)
        #expect(result.rows[.deleted]?.map(\.path) == [path("Documents/b.txt")])
        #expect(result.reasons == [path("Documents/locked.txt"): "unreadable:13"])
    }

    @Test func aVersionIsShownFromATemporaryFile() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        try fixture.write("newer", to: "a.txt")
        await fixture.backUp(model)
        let catalog = try app.catalog(of: model.preset), source = try await catalog.sources()[0].id
        let versions = try await catalog.history(of: path("a.txt"), source: source), look = QuickLookModel(model, in: app)
        look.show(versions[1])
        #expect(look.loading?.name == "a.txt")
        await look.finish()
        let first = try #require(look.file)
        #expect(try String(contentsOf: first, encoding: .utf8) == "one" && look.loading == nil && app.problem == nil)

        look.show(versions[0])
        #expect(look.file == nil && !FileManager.default.fileExists(atPath: first.path))
        await look.finish()
        let second = try #require(look.file)
        #expect(try String(contentsOf: second, encoding: .utf8) == "newer")
        look.close()
        #expect(look.file == nil && !FileManager.default.fileExists(atPath: second.path))

        try Data("other".utf8).write(to: fixture.destination.appending(path: model.preset.destinationSubfolder! + "/Current/Documents/a.txt"))
        look.show(versions[0])
        await look.finish()
        #expect(look.file == nil && look.loading == nil && app.problem as? RestoreProblem == .damaged)
    }

    @Test func aPauseReachesThePartOfTheJobThatRuns() async throws {
        let calls = Mutex<Set<String>>([]), job = Job(.backup, sleep: SleepPolicy()) { paused in calls.withLock { _ = $0.insert("backup \(paused)") } }
        job.pause()
        job.setPause { paused in calls.withLock { _ = $0.insert("check \(paused)") } }
        #expect(job.isPaused)
        job.resume()
        while calls.withLock({ $0.count }) < 3 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(calls.withLock { $0 } == ["backup true", "check true", "check false"])
        job.pause()
        job.setPause(nil)
        #expect(!job.isPaused && !job.canPause)
    }

    @Test func aNewSpeedLimitReachesABackupThatRuns() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write(String(repeating: "a", count: 2_000_000), to: "a.txt")
        let model = try fixture.addPreset()
        app.change(model) { $0.speedLimit = SpeedLimit(bytesPerSecond: 1_000) }
        #expect(try app.duplicate(model, name: "Copy").preset.speedLimit == model.preset.speedLimit)
        app.startBackup(model)
        while model.job?.progress.bytesRead ?? 0 == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.isBusy)
        app.change(model) { $0.speedLimit = nil }
        await fixture.wait(model)
        #expect(model.status == .complete)
    }

    /// Everything is due after a month, and the backup finds the damage by itself.
    private func makeCheckDue(_ fixture: AppFixture, _ model: PresetModel) throws {
        let file = fixture.root.appending(path: "support/Catalogs/\(model.preset.backupSetID!.uuidString).sqlite.checked")
        try JSONEncoder().encode(CheckRecord(now: .now - 40 * 86_400)).write(to: file)
    }

    @Test func aBackupChecksAPartAndWarnsAboutDamage() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        #expect(model.health.roundStartedAt != nil && model.health.completedAt == nil && model.status == .complete)
        let copy = fixture.destination.appending(path: model.preset.destinationSubfolder! + "/Current/Documents/a.txt")
        try Data("two".utf8).write(to: copy)

        app.change(model) { $0.checksParts = false }
        try makeCheckDue(fixture, model)
        await fixture.backUp(model)
        #expect(model.status == .complete && model.health.problems.isEmpty)

        app.change(model) { $0.checksParts = nil }
        await fixture.backUp(model)
        #expect(model.attempt?.outcome == .complete && model.failure == nil)
        #expect(model.status == .needsAttention && model.health.problems.map(\.path) == [path("Documents/a.txt")])

        // A new start still knows.
        let again = AppModel(folder: fixture.root.appending(path: "support"))
        await again.load()
        #expect(again.presets[0].status == .needsAttention)

        app.markDamageSeen(model)
        while model.health.hasNews { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.status == .complete && model.health.problems.count == 1)
    }

    @Test func aLostCatalogComesBackFromTheDestination() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        let catalogs = fixture.root.appending(path: "support/Catalogs")
        for name in try FileManager.default.contentsOfDirectory(atPath: catalogs.path) where name.contains("sqlite") {
            try FileManager.default.removeItem(at: catalogs.appending(path: name))
        }
        await fixture.backUp(model)
        guard case RunFailure.missingCatalog? = model.failure else { Issue.record("\(model.failure as Any)"); return }
        fixture.app.startImport(for: model)
        await fixture.wait(model)
        #expect(model.failure == nil && model.runs.count == 1)
        await fixture.backUp(model)
        #expect(model.status == .complete && model.report?.copied.count == 0)
    }

    @Test func anotherMacFindsTheBackupAndContinuesIt() async throws {
        let fixture = try AppFixture()
        try fixture.write("one", to: "a.txt")
        let model = try fixture.addPreset()
        await fixture.backUp(model)
        #expect(try await fixture.app.findBackup(in: fixture.destination).isEmpty)   // in use here

        let other = AppModel(folder: fixture.root.appending(path: "other mac"))
        let set = fixture.destination.appending(path: "Glider Backups/Work")
        for folder in [fixture.destination, set.deletingLastPathComponent(), set] {
            #expect(try await other.findBackup(in: folder).map(\.name) == ["Work"], "\(folder.lastPathComponent)")
        }
        let (connected, report, settings) = try await other.connect(other.findBackup(in: fixture.destination)[0])
        #expect(report.sources.map(\.folderName) == ["Documents"])
        await other.refresh(connected)
        #expect(connected.runs.count == 1 && connected.preset.sources.isEmpty)
        #expect(settings?.preset.name == "Work")
        var draft = PresetDraft(connected.preset)
        #expect(draft.issues.isEmpty)
        try draft.setSource(named: "Documents", to: fixture.source)
        #expect(draft.consequences.isEmpty)
        try other.save(draft.result(besides: []))
        other.startBackup(connected)
        while connected.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(connected.status == .complete && connected.report?.copied.count == 0)
    }

    @Test func anotherMacGoesOnWithTheSettings() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        try fixture.write("two", to: "node_modules/b.js")
        let model = try fixture.addPreset(), own = RuleProfile(name: "Mine", rules: [Rule(kind: .fileExtension("iso"))])
        app.save(app.profiles + [own])
        app.setProfile("development", isOn: true, in: model)
        app.setProfile(own.id, isOn: true, in: model)
        app.exclude(path("Documents/old"), in: model)
        var automation = Automation()
        automation.schedule = .every(minutes: 60)
        app.setAutomation(automation, of: model)
        app.change(model) {
            $0.name = "Renamed"
            $0.retention.days = 30
            $0.speedLimit = SpeedLimit(bytesPerSecond: 1_000_000)
        }
        await fixture.backUp(model)

        let file = fixture.destination.appending(path: "\(model.preset.destinationSubfolder!)/.glider/preset.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains(fixture.root.path) && !text.contains(NSUserName()) && !text.contains(model.preset.destinationSubfolder!))

        let other = AppModel(folder: fixture.root.appending(path: "other mac"))
        let (connected, _, settings) = try await other.connect(other.findBackup(in: fixture.destination)[0])
        var draft = PresetDraft(connected.preset)
        try draft.setSource(named: "Documents", to: fixture.source)
        let now = Date(timeIntervalSince1970: 1_900_000_000), new = try other.use(#require(settings), in: draft.preset, now: now)
        try other.save(new)
        #expect(new.id == connected.id && new.backupSetID == model.preset.backupSetID && new.destination == connected.preset.destination)
        #expect(new.name == "Renamed" && new.retention.days == 30 && new.speedLimit == model.preset.speedLimit && new.rules == model.preset.rules)
        #expect(new.automation?.schedule == .every(minutes: 60) && new.automation?.since == now)
        #expect(new.profileIDs == ["development", own.id] && other.profiles == app.profiles)
        other.startBackup(connected)
        while connected.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(connected.status == .complete && connected.report?.copied.count == 0 && connected.report?.outOfScope.isEmpty == true)
    }

    /// Only for somebody who has chosen a folder of iCloud Drive on this Mac, too. Nothing is backed up here.
    @Test func foldersOfAppsInICloudAreNotAddedUnasked() throws {
        let fixture = try AppFixture(), app = fixture.app, cloud = CloudFolder.container.appending(path: "com~apple~CloudDocs").path
        var old = Preset(
            name: "Work", sources: [.init(folderName: "iCloud Drive", folder: FolderReference(bookmark: Data(), lastKnownPath: cloud))],
            destination: FolderReference(bookmark: Data(), lastKnownPath: ""), strategy: .versioned)
        old.includesCloudApps = true
        let settings = SavedSettings(old, profiles: [], backupSet: UUID())
        #expect(app.use(settings, in: old).includesCloudApps == true)
        var new = old
        new.sources = []
        #expect(app.use(settings, in: new).includesCloudApps == nil)
    }

    /// Other presets on that Mac must not back up anything else because of this.
    @Test func aProfileThatIsDifferentOnThisMacStays() async throws {
        let fixture = try AppFixture(), app = fixture.app, model = try fixture.addPreset()
        app.setProfile("python", isOn: true, in: model)
        app.setProfile("xcode", isOn: true, in: model)
        await fixture.backUp(model)
        let settings = try #require(try await app.location(of: model).savedSettings())

        let other = AppModel(folder: fixture.root.appending(path: "other mac"))
        var profiles = other.profiles
        let python = try #require(profiles.firstIndex { $0.id == "python" })
        profiles[python].rules[0].isEnabled = true
        other.save(profiles)
        let new = other.use(settings, in: Preset(name: "", sources: [], destination: model.preset.destination, strategy: .versioned))
        #expect(new.profileIDs == ["xcode"] && other.profiles[python] == profiles[python])
        #expect(Set(new.rules.map(\.kind)) == Set(app.profiles[python].rules.map(\.kind)))
        #expect(other.profiles.first { $0.id == "xcode" } == app.profiles.first { $0.id == "xcode" })
    }

    @Test func aFolderInTheStorageListCanBeExcludedAndRemoved() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("one", to: "a.txt")
        try fixture.write("large", to: "videos/b.mov")
        let model = try fixture.addPreset(), folder = path("Documents/videos")
        await fixture.backUp(model)
        let details = StorageDetails(of: model, in: app)
        await details.load()
        #expect(details.use?.files.count == 2)
        #expect(!details.canExclude(path("Documents"), isFolder: true) && details.canExclude(folder, isFolder: true))
        details.exclude(folder)
        #expect(details.isExcluded(folder, isFolder: true) && details.isExcluded(path("Documents/videos/b.mov"), isFolder: false))
        #expect(!details.canExclude(folder, isFolder: true) && details.canExclude(path("Documents/a.txt"), isFolder: false))
        #expect(try fixture.current(model) == ["a.txt", "videos", "videos/b.mov"])

        let cleanup = CleanupModel(.excludedFiles, of: model, in: app)
        await cleanup.load()
        cleanup.confirm()
        await fixture.wait(model)
        #expect(try fixture.current(model) == ["a.txt"])
        await details.load()
        #expect(details.use?.files.map(\.path) == [path("Documents/a.txt")])
    }

    @Test func aProfileStartsWithAllItsRules() async throws {
        let fixture = try AppFixture(), app = fixture.app
        try fixture.write("a", to: "a.txt")
        try fixture.write("b", to: "node_modules/b.js")
        let model = try fixture.addPreset()
        app.setProfile("development", isOn: true, in: model)
        #expect(app.profiles[0].rules.allSatisfy { $0.isEnabled })
        #expect(app.profiles.dropFirst().allSatisfy { $0.rules.allSatisfy { !$0.isEnabled } })
        await fixture.backUp(model)
        #expect(try fixture.current(model) == ["a.txt"])

        // A choice stays, also if the profile is turned off and on again.
        var profiles = app.profiles
        profiles[0].rules[1].isEnabled = false
        app.save(profiles)
        app.setProfile("development", isOn: false, in: model)
        #expect(model.preset.profileIDs.isEmpty)
        app.setProfile("development", isOn: true, in: model)
        #expect(model.preset.profileIDs == ["development"])
        #expect(app.profiles == profiles)
    }

    @Test func aProfileDoesNotChangeForAnotherPreset() throws {
        let fixture = try AppFixture(), app = fixture.app
        let first = try fixture.addPreset()
        var draft = try fixture.draft()
        draft.preset.name = "Other"
        let second = try app.save(draft.result(besides: app.presets.map(\.preset)))
        app.change(first) { $0.profileIDs = ["development"] }
        app.setProfile("development", isOn: true, in: second)
        #expect(second.preset.profileIDs == ["development"])
        #expect(app.profiles == RuleProfile.builtIn)
    }

    @Test func savedProfilesKeepNewRules() throws {
        let fixture = try AppFixture(), app = fixture.app
        var profiles = app.profiles
        profiles[0].rules[0].isEnabled = true
        profiles[0].rules.append(Rule(kind: .folderName("generated")))
        profiles.append(RuleProfile(name: "Mine", rules: [Rule(kind: .fileExtension("log"))]))
        app.save(profiles)
        // As if an older version had written the file, which did not know the last rule.
        let file = app.files.profiles
        let loaded = try ProfileFile(url: file).load()
        #expect(loaded == profiles)
        let known = profiles[0].rules[1].id
        let text = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: known, with: "development.folder.gone")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let merged = try ProfileFile(url: file).load()
        #expect(merged[0].rules.map(\.id) == profiles[0].rules.map(\.id))
        #expect(merged[0].rules[0].isEnabled && !merged[0].rules[1].isEnabled)
    }
}
