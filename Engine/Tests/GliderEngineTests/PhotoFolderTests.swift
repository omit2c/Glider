import Foundation
import Testing
@testable import GliderEngine

/// How photos are sorted by their date.
@Suite(.timeLimit(.minutes(1))) struct PhotoFolderTests {
    @Test func theUsualFoldersAreNotSaved() throws {
        var settings = PhotoSettings()
        #expect(settings.folders == .month)
        for folders in PhotoSettings.Folders.allCases {
            settings.folders = folders
            let data = try JSONEncoder().encode(settings)
            #expect(try JSONDecoder().decode(PhotoSettings.self, from: data).folders == folders)
            #expect(String(decoding: data, as: UTF8.self).contains("folders") == (folders != .month))
        }
    }

    @Test(arguments: [
        (.year, "2024", "2025"), (.month, "2024/2024-12", "2025/2025-01"), (.day, "2024/2024-12/2024-12-31", "2025/2025-01/2025-01-01"),
    ] as [(PhotoSettings.Folders, String, String)])
    func theDayIsThatOfThePlace(folders: PhotoSettings.Folders, here: String, there: String) throws {
        var names = PhotoNames(PhotoRegistry(), known: [], folders: folders, timeZone: .gmt)
        // Half an hour before midnight in London, and after it in Berlin.
        var item = PhotoItem(id: "a", created: Date(timeIntervalSince1970: 1_735_687_800), files: [.init(role: .photo, name: "IMG_1.HEIC", size: 1)])
        #expect(names.place(for: item).folder == here)
        item = PhotoItem(id: "b", created: item.created, files: item.files)
        item.secondsFromGMT = 3600
        #expect(names.place(for: item).folder == there)
        item = PhotoItem(id: "c", created: nil, files: item.files)
        #expect(names.place(for: item).folder == "Without Date")
        #expect(names.place(for: item, inShared: "Trip").folder == "Trip")
    }

    @Test func aChangeOnlyCountsForNewPhotos() async throws {
        let backup = try BackupFixture(.mirror)
        backup.saved.sources = [.init(photos: PhotoSettings())]
        let library = try FakePhotoLibrary(file: backup.photoFile)
        func item(_ name: String) -> FakePhotoLibrary.Item { .init([.init(.photo, name, name)], created: Date(timeIntervalSince1970: 1_721_044_800)) }
        func files() throws -> Set<String> {
            try Set(backup.contents(of: backup.set.appending(path: "Current/Photos")).filter { $0.value != "folder" }.keys)
        }
        try library.change { $0.items["old"] = item("IMG_1.HEIC") }
        #expect(await backup.photoCoordinator(library).run().status == .complete)

        backup.saved.photos?.folders = .day
        backup.saved.photos?.hidden = .separate
        try library.change { state in
            state.items["new"] = item("IMG_1.HEIC")
            state.items["hidden"] = item("IMG_2.HEIC")
            state.items["hidden"]!.isHidden = true
            // An edit belongs next to its original, wherever that is.
            state.items["old"]!.files.append(.init(.editedPhoto, "Full.jpg", "edited"))
            state.items["old"]!.adjusted = Date(timeIntervalSince1970: 1_722_000_000)
        }
        _ = library.takeReads()
        for _ in 0..<2 {
            let report = await backup.photoCoordinator(library).run()
            #expect(report.status == .complete && report.deleted.files == 0 && report.moved.files == 0)
            #expect(try files() == [
                "2024/2024-07/IMG_1.HEIC", "2024/2024-07/IMG_1_edited.jpg", "2024/2024-07/2024-07-15/IMG_1.HEIC", "Hidden/2024/2024-07/2024-07-15/IMG_2.HEIC",
            ])
        }
        #expect(library.takeReads().count == 3)
    }
}
