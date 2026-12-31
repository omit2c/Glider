import Foundation
@testable import GliderEngine
import Testing
@testable import GliderState

@Suite(.timeLimit(.minutes(2))) @MainActor struct PhotoPresetTests {
    private let fixture: AppFixture
    private var app: AppModel { fixture.app }

    init() throws {
        fixture = try AppFixture()
        try fixture.photos.change { state in
            for number in 0..<30 {
                state.items["\(number)"] = .init(
                    [.init(.photo, "IMG_\(number).HEIC", "photo \(number)")], created: Date(timeIntervalSince1970: 1_719_831_600 + Double(number)))
            }
        }
    }

    private func addPreset() throws -> PresetModel {
        var draft = PresetDraft()
        draft.isPhotos = true
        draft.preset.name = "Photos"
        try draft.setDestination(fixture.destination)
        #expect(draft.issues.isEmpty)
        return try app.save(draft.result(besides: []))
    }

    @Test func theKindOfAPresetIsChosenOnce() throws {
        var draft = PresetDraft()
        try draft.addSource(fixture.source)
        draft.preset.name = "Mine"
        draft.preset.cloudMode = .localOnly
        draft.isPhotos = true
        #expect(draft.preset.sources.map(\.place) == [.photos(PhotoSettings())])
        #expect(draft.preset.strategy == .incremental && draft.preset.cloudMode == .saveSpace && draft.preset.name == "Mine")
        draft.photos.albums = .folders
        draft.photos.includesShared = true
        #expect(draft.preset.photos == PhotoSettings(albums: .folders, includesShared: true))
        draft.isPhotos = false
        #expect(draft.preset.sources.isEmpty && draft.preset.strategy == .versioned)
        draft.photos.includesShared = true
        #expect(draft.preset.sources.isEmpty)

        draft.isPhotos = true
        var known = PresetDraft(draft.preset)
        known.isPhotos = false
        #expect(known.isPhotos)
    }

    @Test func aPhotoPresetBacksUpAndKnowsHowFarItIs() async throws {
        let model = try addPreset()
        let preview = PreviewModel(model, in: app)
        preview.start()
        await preview.finish()
        #expect(preview.result?.photos == PhotoCount(items: 30, toCopy: 30))
        await fixture.backUp(model)
        #expect(model.status == .complete && model.photos == PhotoProgress(items: 30, backedUp: 30))
        #expect(model.suggestions.isEmpty)

        let again = AppModel(folder: fixture.root.appending(path: "support"))
        await again.load()
        #expect(again.presets.first?.photos == PhotoProgress(items: 30, backedUp: 30))
    }

    @Test func whatIsLeftOutHasAPlaceOfItsOwnInThePreview() async throws {
        let model = try addPreset()
        await fixture.backUp(model)
        try fixture.photos.change { state in
            for id in ["1", "2"] { state.items[id]!.isScreenshot = true }
            state.items["3"] = nil
            state.library = UUID()
        }
        app.change(model) { $0.photos?.exclusions.kinds = [.screenshots] }
        let preview = PreviewModel(model, in: app)
        preview.start()
        await preview.finish()
        let result = try #require(preview.result)
        #expect(result.photos?.excluded.files == 2 && result.photos?.items == 27)
        #expect(result.counts[.excluded] == 2 && result.counts[.outOfScope] == 1 && result.summary.outOfScope.files == 1 && result.holds.isEmpty)

        // The backup has not seen yet that they are screenshots.
        await fixture.backUp(model)
        let cleanup = CleanupModel(.excludedFiles, of: model, in: app)
        await cleanup.load()
        #expect(cleanup.paths.map(\.path) == [path("Photos/2024/2024-07/IMG_1.HEIC"), path("Photos/2024/2024-07/IMG_2.HEIC")])
    }

    @Test func photosThatWaitForSpaceAreNoProblems() throws {
        let model = try addPreset()
        func omission(_ code: String) throws -> OmittedItem {
            try #require(OmittedItem(.init(sourceID: 1, path: path("\(code).HEIC"), reason: code, isAccepted: false, fallback: nil), sources: [1: "Photos"]))
        }
        model.photos = PhotoProgress(items: 5, backedUp: 3)
        model.omissions = [try omission("waitsForLocalSpace")]
        #expect(model.isWaitingForSpace && model.problems.isEmpty && model.openOmissions.count == 1)
        model.omissions.append(try omission("downloadStalled"))
        #expect(!model.isWaitingForSpace && model.problems.count == 1)
    }

    @Test func missingPhotosCanBeTreatedAsDeleted() async throws {
        let model = try addPreset()
        await fixture.backUp(model)
        try fixture.photos.change { state in
            state.library = UUID()
            state.items["7"] = nil
        }
        await fixture.backUp(model)
        #expect(model.status == .complete && model.missingPhotos == [path("Photos/2024/2024-07/IMG_7.HEIC")])
        app.treatMissingAsDeleted(in: model)
        await fixture.wait(model)
        #expect(model.status == .complete && model.missingPhotos.isEmpty && model.report?.deleted.files == 1)
    }

    @Test func aLockedHiddenAlbumIsNoticed() async throws {
        let model = try addPreset()
        #expect(model.hiddenPhotos == nil)
        await fixture.backUp(model)
        #expect(model.hiddenPhotos == HiddenPhotos.none)
        try fixture.photos.change { $0.items["7"]!.isHidden = true }
        app.change(model) { $0.photos?.hidden = .separate }
        let preview = PreviewModel(model, in: app)
        preview.start()
        await preview.finish()
        #expect(preview.result?.rows[.moved]?.map(\.path) == [path("Photos/Hidden/2024/2024-07/IMG_7.HEIC")] && preview.result?.counts[.removed] == nil)
        await fixture.backUp(model)
        #expect(model.hiddenPhotos == .found && model.report?.moved.files == 1)

        try fixture.photos.change { state in
            state.library = UUID()
            state.items["7"] = nil
        }
        await fixture.backUp(model)
        #expect(model.hiddenPhotos == .disappeared && model.missingPhotos == [path("Photos/Hidden/2024/2024-07/IMG_7.HEIC")])
        app.change(model) { $0.photos?.hidden = .excluded }
        #expect(model.hiddenPhotos == nil)
    }

    @Test func anotherLibraryIsOneQuestion() async throws {
        let model = try addPreset()
        await fixture.backUp(model)
        try fixture.photos.change { state in
            state.library = UUID()
            state.items = ["other": state.items["1"]!]
        }
        await fixture.backUp(model)
        #expect(model.holds == [.init(source: Preset.Source.photosFolder, reason: .newFolder)])
        let preview = PreviewModel(model, in: app, approving: model.holds[0])
        preview.start()
        await preview.finish()
        #expect(preview.result?.holds.isEmpty == true && preview.result?.photos == PhotoCount(items: 1, toCopy: 1))
    }
}
