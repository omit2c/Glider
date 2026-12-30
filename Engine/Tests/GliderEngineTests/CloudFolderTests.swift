import Foundation
import Testing
@testable import GliderEngine

/// Containers made by hand in a temporary folder.
@Suite final class CloudFolderTests {
    private let container = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "containers-\(UUID().uuidString)")

    init() throws {
        for name in ["com~apple~CloudDocs", "iCloud~org~example~Zebra/Documents", "iCloud~org~example~apes/Documents",
                     "iCloud~org~example~Hidden/Documents", ".Trash/Documents", "iCloud~org~example~Empty"] {
            try FileManager.default.createDirectory(at: container.appending(path: name), withIntermediateDirectories: true)
        }
        chflags(container.appending(path: "iCloud~org~example~Hidden").path, UInt32(UF_HIDDEN))
        try Data().write(to: container.appending(path: "a file"))
    }

    deinit {
        chmod(container.appending(path: "iCloud~org~example~Zebra/Documents").path, 0o755)
        try? FileManager.default.removeItem(at: container)
    }

    private func preset(_ sources: [Preset.Source] = []) -> Preset {
        Preset(name: "Test", sources: sources, destination: .init(bookmark: Data(), lastKnownPath: "/x"), strategy: .mirror)
    }

    @Test func onlyVisibleContainersAreFound() throws {
        let found = try CloudFolder.visible(in: container)
        #expect(found.map(\.displayName) == ["iCloud Drive", "apes", "Zebra"])
        #expect(found.map { $0.url.lastPathComponent } == ["com~apple~CloudDocs", "Documents", "Documents"])
        #expect(found.allSatisfy { $0.problem == nil } && found[0].isDrive && !found[1].isDrive)
        // An app that has stored its first file.
        chflags(container.appending(path: "iCloud~org~example~Hidden").path, 0)
        #expect(try CloudFolder.visible(in: container).map(\.displayName) == ["iCloud Drive", "apes", "Hidden", "Zebra"])
    }

    @Test func aFolderThatCannotBeOpenedSaysSo() throws {
        chmod(container.appending(path: "iCloud~org~example~Zebra/Documents").path, 0)
        let found = try CloudFolder.visible(in: container)
        #expect(found.map(\.problem) == [nil, nil, EACCES])
        var preset = preset()
        try preset.addSources(for: found)
        #expect(preset.sources.map(\.folderName) == ["iCloud Drive", "apes"])
        #expect(throws: POSIXError(.ENOENT)) { try CloudFolder.visible(in: container.appending(path: "missing")) }
    }

    @Test func newFoldersAreAddedOnceWithNamesOfTheirOwn() throws {
        // The user has chosen iCloud Drive before, and another source has the name of an app.
        let drive = container.appending(path: "com~apple~CloudDocs")
        var preset = preset([
            .init(folderName: "Cloud", folder: .init(bookmark: Data(), lastKnownPath: drive.path)),
            .init(folderName: "APES", folder: .init(bookmark: Data(), lastKnownPath: "/elsewhere")),
        ])
        for _ in 0..<2 {
            try preset.addSources(for: CloudFolder.visible(in: container))
            #expect(preset.sources.map(\.folderName) == ["Cloud", "APES", "apes 2", "Zebra"])
        }
        #expect(preset.problems.isEmpty)
    }

    /// In the sandbox, the user picks these folders one by one.
    @Test func aChosenFolderOfAnAppGetsTheNameOfTheApp() throws {
        let app = container.appending(path: "iCloud~org~example~apes/Documents")
        #expect(CloudFolder(at: app, in: container)?.displayName == "apes")
        #expect(CloudFolder(at: container.appending(path: "com~apple~CloudDocs"), in: container)?.displayName == "iCloud Drive")
        try FileManager.default.createDirectory(at: app.appending(path: "Letters"), withIntermediateDirectories: true)
        for other in [app.appending(path: "Letters"), app.deletingLastPathComponent(), container, container.deletingLastPathComponent()] {
            #expect(CloudFolder(at: other, in: container) == nil)
        }
    }
}
