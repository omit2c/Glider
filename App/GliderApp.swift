import GliderEngine
import GliderState
import SwiftUI

@main struct GliderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Glider", id: "main") {
            MainWindow()
                .environment(delegate.app)
                .environment(delegate.navigation)
        }
        .defaultSize(width: 980, height: 700)
        .commands { AppCommands(app: delegate.app, navigation: delegate.navigation) }

        Settings {
            SettingsView().environment(delegate.app)
        }

        MenuBarExtra {
            MenuBarMenu(app: delegate.app, navigation: delegate.navigation)
        } label: {
            MenuBarLabel(app: delegate.app)
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let app: AppModel
    let navigation = Navigation()

    override init() {
        var folder = AppModel.defaultFolder
        #if DEBUG
        // Lets a developer try things out without touching the real presets.
        if let path = ProcessInfo.processInfo.environment["GLIDER_FOLDER"] { folder = URL(filePath: path) }
        #endif
        app = AppModel(folder: folder, describe: Texts.error)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            await app.load()
            navigation.selection = navigation.selection ?? app.presets.first?.id
        }
    }

    /// Backups go on without the window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Lets a running backup save its progress first. A destination that does not answer cannot hold this up for
    /// long, because the next run copes with an interruption.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard app.isWorking else { return .terminateNow }
        Task {
            await app.stopAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// What the window shows. The menus can change it, too.
@MainActor @Observable final class Navigation {
    enum Tab: Hashable { case overview, restore, exclusions }

    enum Sheet: Identifiable {
        case newPreset
        case edit(PresetModel)
        case connect
        case preview(PreviewModel)
        case restore(RestoreModel)
        case cleanup(CleanupModel)

        var id: String {
            switch self {
            case .newPreset: "new"
            case .edit(let model): "edit \(model.id)"
            case .connect: "connect"
            case .preview(let model): "preview \(ObjectIdentifier(model))"
            case .restore(let model): "restore \(ObjectIdentifier(model))"
            case .cleanup(let model): "cleanup \(ObjectIdentifier(model))"
            }
        }
    }

    var selection: Preset.ID?
    var tab = Tab.overview
    var sheet: Sheet?

    /// The first backup starts from a preview, so nobody copies the wrong folders for hours.
    func backUp(_ model: PresetModel, in app: AppModel) {
        if model.hasBackup { app.startBackup(model) } else { preview(model, in: app) }
    }

    func preview(_ model: PresetModel, in app: AppModel, approving hold: PresetModel.Hold? = nil) {
        selection = model.id
        sheet = .preview(PreviewModel(model, in: app, approving: hold))
    }
}

struct AppCommands: Commands {
    let app: AppModel
    let navigation: Navigation

    private var model: PresetModel? { app.model(navigation.selection) }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Preset…") { navigation.sheet = .newPreset }.keyboardShortcut("n")
            Button("Connect Existing Backup…") { navigation.sheet = .connect }
        }
        CommandMenu("Backup") {
            Button("Back Up Now") { if let model { navigation.backUp(model, in: app) } }
                .keyboardShortcut("b")
                .disabled(model.map { $0.isBusy || $0.preset.sources.isEmpty } ?? true)
            Button("Preview…") { if let model { navigation.preview(model, in: app) } }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(model.map { $0.isBusy || $0.preset.sources.isEmpty } ?? true)
            Divider()
            if let job = model?.job, job.isPaused {
                Button("Resume") { job.resume() }
            } else {
                Button("Pause") { model?.job?.pause() }.disabled(model?.job?.canPause != true)
            }
            Button("Stop") { if let model { app.stop(model) } }
                .keyboardShortcut(".")
                .disabled(model?.isBusy != true || model?.job?.isStopping == true)
            Divider()
            Button("Edit Preset…") { if let model { navigation.sheet = .edit(model) } }
                .keyboardShortcut("e")
                .disabled(model?.isBusy ?? true)
        }
        CommandGroup(before: .sidebar) {
            ForEach(Array([Navigation.Tab.overview, .restore, .exclusions].enumerated()), id: \.offset) { index, tab in
                Button(tab.title) { navigation.tab = tab }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                    .disabled(model == nil)
            }
            Divider()
        }
    }
}

extension Navigation.Tab {
    var title: LocalizedStringKey {
        switch self {
        case .overview: "Overview"
        case .restore: "Restore"
        case .exclusions: "Exclusions"
        }
    }
}
