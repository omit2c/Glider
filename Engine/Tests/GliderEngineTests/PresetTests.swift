import Foundation
import Testing
@testable import GliderEngine

@Suite struct PresetTests {
    /// Removes the folder when the test ends.
    final class Folder {
        let url = FileManager.default.temporaryDirectory.appending(path: "presets-\(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private let folder = Folder()
    private var store: PresetStore { PresetStore(folder: folder.url) }

    private func source(_ name: String, _ path: String? = nil) -> Preset.Source {
        Preset.Source(folderName: name, folder: FolderReference(bookmark: Data([1, 2]), lastKnownPath: path ?? "/Users/me/\(UUID())"))
    }

    private func preset(_ sources: [Preset.Source]) -> Preset {
        Preset(
            name: "Projects", sources: sources,
            destination: FolderReference(bookmark: Data([3]), lastKnownPath: "/Volumes/Backups"), strategy: .versioned)
    }

    private func file(of preset: Preset) -> URL { folder.url.appending(path: "\(preset.id.uuidString).json") }

    private func write(_ text: String, for preset: Preset) throws {
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file(of: preset))
    }

    // MARK: Storage

    @Test func readsPresetsFromBeforeAcceptedOmissions() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var preset = Preset(name: "Old", sources: [], destination: .init(bookmark: Data(), lastKnownPath: "/x"), strategy: .mirror)
        try PresetStore.write(preset, to: file)
        var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var values = try #require(document["preset"] as? [String: Any])
        #expect(values.removeValue(forKey: "acceptedOmissions") != nil)
        document["preset"] = values
        document["format"] = 1
        try JSONSerialization.data(withJSONObject: document).write(to: file)
        #expect(try PresetStore.read(file) == preset)

        preset.acceptedOmissions = [try RelativePath("S/locked")]
        try PresetStore.write(preset, to: file)
        #expect(try PresetStore.read(file) == preset)
    }

    @Test func roundTripKeepsEverything() throws {
        var preset = preset([source("cafe\u{301}"), source("Desktop")])
        preset.retention = Retention(days: 30)
        preset.profileIDs = ["xcode", "python"]
        preset.rules = [Rule(kind: .path(try RelativePath("Desktop/old"))), Rule(isEnabled: false, kind: .pattern("*.log"))]
        preset.exceptions = [try RelativePath("Desktop/build/cafe\u{301}")]
        preset.cloudMode = .localOnly
        preset.downloadBudget = 5
        preset.freeSpaceReserve = 0
        preset.concurrency = ConcurrencyLimits(smallCopies: 8, downloads: 2)
        preset.destinationVolume = .network(share: "backups")
        preset.destinationSubfolder = "Glider Backups/Projects"
        preset.backupSetID = UUID()
        preset.checksParts = false
        preset.suggestions.files = 7
        preset.suggestions.folderNames = ["out"]
        try store.save(preset)
        let loaded = try store.load()
        #expect(loaded.presets == [preset])
        #expect(loaded.problems.isEmpty)
        // Swift compares strings without regard to the Unicode form, the file system may not.
        #expect(loaded.presets.first?.sources[0].folderName.utf8.elementsEqual("cafe\u{301}".utf8) == true)
    }

    @Test func findsAnItemOfASourceOnThisMac() throws {
        let preset = preset([source("Notes", "/Users/me/iCloud/Notes"), source("Notes 2", "/Users/me/Notes")])
        #expect(preset.url(of: path("Notes 2/a/Bäcker.txt"))?.path == "/Users/me/Notes/a/Bäcker.txt")
        #expect(preset.url(of: path("Notes"))?.path == "/Users/me/iCloud/Notes")
        #expect(preset.url(of: path("Other/a")) == nil)
    }

    @Test func startsWithSafeDefaults() {
        let preset = preset([])
        #expect(preset.cloudMode == .saveSpace)
        #expect(preset.retention.days == nil)
        #expect(preset.concurrency == ConcurrencyLimits())
    }

    @Test func missingFolderHoldsNoPresets() throws {
        #expect(try store.load().presets.isEmpty)
    }

    @Test func savesChangesAndRemoves() throws {
        var preset = preset([source("A")])
        try store.save(preset)
        preset.name = "Renamed"
        try store.save(preset)
        #expect(try store.load().presets.map(\.name) == ["Renamed"])
        try store.remove(preset.id)
        #expect(try store.load().presets.isEmpty)
    }

    @Test(arguments: [
        (#"{"format": 99, "future": true}"#, PresetError.newerFormat(99)),
        (#"{"format": 1, "preset": {"#, nil),
        (#"{"format": 0}"#, nil),
        ("", nil),
    ])
    func refusedFileIsReportedAndLeftAlone(text: String, expected: PresetError?) throws {
        let good = preset([source("A")]), bad = preset([source("B")])
        try store.save(good)
        try write(text, for: bad)
        let loaded = try store.load()
        #expect(loaded.presets == [good])
        #expect(loaded.problems.map(\.file.lastPathComponent) == [file(of: bad).lastPathComponent])
        let error = try #require(loaded.problems.first?.error)
        if let expected { #expect(error == expected) } else {
            guard case .damaged = error else { Issue.record("\(error)"); return }
        }
        #expect(throws: error) { try store.save(bad) }
        #expect(try Data(contentsOf: file(of: bad)) == Data(text.utf8))
    }

    @Test func unsafePathInAFileIsReported() throws {
        var preset = preset([source("A")])
        preset.exceptions = [try RelativePath("A/here")]
        try store.save(preset)
        let text = try String(contentsOf: file(of: preset), encoding: .utf8)
        try write(text.replacingOccurrences(of: "A/here", with: "A/../here"), for: preset)
        guard case .damaged? = try store.load().problems.first?.error else { Issue.record("accepted"); return }
    }

    @Test func copiedFileDoesNotCreateATwin() throws {
        let preset = preset([source("A")])
        try store.save(preset)
        try FileManager.default.copyItem(at: file(of: preset), to: folder.url.appending(path: "copy.json"))
        let loaded = try store.load()
        #expect(loaded.presets == [preset])
        #expect(loaded.problems.map(\.error) == [.wrongFileName])
    }

    @Test func invalidPresetIsNotSaved() throws {
        let bad = preset([source("..")])
        #expect(throws: PresetError.invalid(bad.problems)) { try store.save(bad) }
        #expect(!FileManager.default.fileExists(atPath: file(of: bad).path))
    }

    // MARK: Validation

    @Test(arguments: ["", ".", "..", "a/b", "/a", "a\0", "a\nb", ".hidden", " a", "a ", "a.", "a:b", String(repeating: "x", count: 256)])
    func unsafeFolderNames(name: String) {
        let source = source(name)
        #expect(preset([source]).problems == [.unsafeFolderName(source.id)])
    }

    @Test(arguments: [("Docs", "Docs"), ("Docs", "DOCS"), ("caf\u{E9}", "cafe\u{301}"), ("\u{C9}t\u{E9}", "e\u{301}te\u{301}")])
    func folderNamesThatOnlyDifferInSpelling(first: String, second: String) {
        let sources = [source(first), source("Other"), source(second)]
        #expect(preset(sources).problems == [.sameFolderName(sources[0].id, sources[2].id)])
    }

    @Test func overlappingSources() {
        let sources = [source("A", "/Users/me/Documents/Work"), source("B", "/Users/me/documents"), source("C", "/Users/me/Documents 2")]
        #expect(preset(sources).problems == [.overlap(outer: sources[1].id, inner: sources[0].id)])
        let twins = [source("A", "/x"), source("B", "/x/")]
        #expect(preset(twins).problems == [.overlap(outer: twins[0].id, inner: twins[1].id)])
    }

    @Test func numbersMustBePositive() {
        var preset = preset([])
        preset.retention.days = 0
        preset.concurrency.largeCopies = 0
        preset.downloadBudget = 0
        preset.freeSpaceReserve = -1
        #expect(preset.problems == [.invalidRetention, .invalidConcurrency, .invalidDownloadLimit, .invalidDownloadLimit])
    }

    @Test(arguments: [("Work/Home: a ", "Work-Home- a"), ("Projects", "Projects"), ("..", nil), ("", nil)])
    func suggestsASafeSubfolder(name: String, expected: String?) {
        var preset = preset([])
        preset.name = name
        #expect(preset.suggestedSubfolder == "Glider Backups/" + (expected ?? preset.id.uuidString))
        preset.destinationSubfolder = preset.suggestedSubfolder
        #expect(preset.problems.isEmpty)
    }

    @Test(arguments: ["", "/a", "a/../b", "a//b", ".glider"])
    func unsafeSubfolders(name: String) {
        var preset = preset([])
        preset.destinationSubfolder = name
        #expect(preset.problems == [.unsafeSubfolder])
    }

    @Test func rulesOfChosenProfilesAndOwnRulesApplyTogether() throws {
        var preset = preset([source("A")])
        preset.profileIDs = ["mine"]
        preset.rules = [Rule(kind: .fileExtension("log"))]
        preset.exceptions = [try RelativePath("A/keep.log")]
        let matcher = preset.matcher(profiles: [
            RuleProfile(id: "mine", name: "", rules: [Rule(kind: .folderName("out"))]),
            RuleProfile(id: "other", name: "", rules: [Rule(kind: .folderName("src"))]),
        ])
        #expect(matcher.decision(for: try RelativePath("A/out"), isFolder: true) == .exclude)
        #expect(matcher.decision(for: try RelativePath("A/x.log"), isFolder: false) == .exclude)
        #expect(matcher.decision(for: try RelativePath("A/keep.log"), isFolder: false) == .include)
        #expect(matcher.decision(for: try RelativePath("A/src"), isFolder: true) == .include)
    }
}
