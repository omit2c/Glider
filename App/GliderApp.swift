import GliderEngine
import GliderState
import SwiftUI

@main struct GliderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Glider", id: Navigation.WindowID.main.rawValue) {
            MainWindow()
                .environment(delegate.app)
                .environment(delegate.navigation)
                .environment(delegate.services)
                .environment(delegate.updates)
                .environment(delegate.photos)
        }
        .defaultSize(width: 980, height: 700)
        // The app decides which window to open once it knows why it was launched.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands { AppCommands(app: delegate.app, navigation: delegate.navigation, updates: delegate.updates) }

        // Not a `Settings` scene, because that one cannot have a toolbar next to its title.
        Window("Settings", id: Navigation.WindowID.settings.rawValue) {
            SettingsView()
                .environment(delegate.app)
                .environment(delegate.navigation)
                .environment(delegate.services)
                .environment(delegate.updates)
        }
        .defaultSize(width: 800, height: 620)
        .windowToolbarStyle(.unified)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Window("Welcome to Glider", id: Navigation.WindowID.onboarding.rawValue) {
            OnboardingWindow()
                .environment(delegate.navigation)
                .environment(delegate.services)
                .environment(delegate.photos)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: OnboardingWindow.width, height: OnboardingWindow.contentHeight)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        MenuBarExtra {
            MenuBarMenu(app: delegate.app, navigation: delegate.navigation, updates: delegate.updates)
        } label: {
            MenuBarLabel(app: delegate.app, navigation: delegate.navigation)
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let app: AppModel
    let navigation = Navigation()
    let services: AutomationServices
    let updates: Updates
    let photos = PhotosAccess()
    private var openedFromNotification = false

    override init() {
        var folder = AppModel.defaultFolder
        #if DEBUG
        // Lets a developer try things out without touching the real presets. A copy with another bundle ID never does.
        if let id = Bundle.main.bundleIdentifier, id != "io.github.omit2c.Glider" { folder = URL.applicationSupportDirectory.appending(path: id) }
        if let path = ProcessInfo.processInfo.environment["GLIDER_FOLDER"] { folder = URL(filePath: path) }
        #endif
        app = AppModel(folder: folder, photos: PhotosAccess.library, describe: Texts.error)
        app.sleep.restoreMode()
        let monitor = SystemMonitor(), notifications = Notifications()
        let autopilot = Autopilot(app, state: { await monitor.state() }, notify: { notifications.show($1, about: $0) })
        services = AutomationServices(autopilot, monitor, notifications)
        navigation.autopilot = autopilot
        updates = Updates(app, navigation)
        super.init()
        // Before macOS hands out the shortcut that may have opened Glider.
        Shortcuts.start(app, autopilot)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Has to be set before macOS hands out the click that has opened Glider.
        services.notifications.start()
        services.notifications.open = { [weak self] id in
            guard let self else { return }
            openedFromNotification = true
            navigation.selection = id
            navigation.tab = .overview
            navigation.showWindow()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !openedFromNotification {
            if LoginItem.hasOpenedGlider || Shortcuts.haveOpenedGlider(notification) {
                NSApp.setActivationPolicy(.accessory)
            } else {
                navigation.showEntryWindow(for: app)
            }
        }
        Task {
            await app.load()
            navigation.selection = navigation.selection ?? app.presets.first?.id
            app.sleep.hasMainsPower = SystemMonitor.hasMainsPower
            services.monitor.start { [app, services] in
                if $0 == .powerChanged { app.sleep.hasMainsPower = SystemMonitor.hasMainsPower }
                services.autopilot.handle($0)
            }
            services.autopilot.start()
            Shortcuts.follow(app)
        }
        updates.start()
        if #available(macOS 27.3, *) { Task { await LiveActivities.follow(app) } }
        // Last, because backups go on while this waits for an answer.
        #if !APP_STORE
        if NSApp.activationPolicy() == .regular { warnAboutReadOnlyCopy() }
        #endif
    }

    #if !APP_STORE
    /// Until somebody moves a downloaded app in Finder, macOS may run a hidden, read-only copy of it. An update cannot
    /// replace that one, and neither one that was opened on the disk image.
    private func warnAboutReadOnlyCopy() {
        guard (try? Bundle.main.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Glider cannot update itself from here")
        alert.informativeText = String(localized: "macOS is running a read-only copy of Glider. Quit Glider and drag it to your Applications folder in Finder. If it is already there, drag it to the desktop and back.")
        alert.addButton(withTitle: String(localized: "Quit Glider"))
        alert.addButton(withTitle: String(localized: "Continue"))
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { NSApp.terminate(nil) }
    }
    #endif

    /// Somebody has opened Glider again while it was only in the menu bar.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { navigation.showEntryWindow(for: app) }
        return true
    }

    /// Backups go on without the window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Lets a running backup save its progress first. A destination that does not answer cannot hold this up for
    /// long, because the next run copes with an interruption.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        navigation.isTerminating = true
        services.autopilot.stop()
        QuickLookModel.removeFiles()
        guard app.isWorking || hasLiveActivity else { return .terminateNow }
        Task {
            await app.stopAll()
            if #available(macOS 27.3, *) { await LiveActivities.endAll() }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Also for a moment after the job. macOS would keep showing it without Glider.
    private var hasLiveActivity: Bool {
        if #available(macOS 27.3, *) { LiveActivities.areShown } else { false }
    }
}

/// What the window shows. The menus can change it, too.
@MainActor @Observable final class Navigation {
    enum Tab: Hashable, CaseIterable {
        case overview, restore, exclusions, automation

        /// A preset that can only restore photos has nothing to leave out.
        @MainActor static func all(for model: PresetModel) -> [Tab] {
            allCases.filter { $0 != .exclusions || !model.isPhotos || model.preset.photos != nil }
        }
    }

    enum Sheet: Identifiable {
        case newPreset(startsWithPhotos: Bool = false)
        case edit(PresetModel)
        case connect
        case preview(PreviewModel)
        case restore(RestoreModel)
        case cleanup(CleanupModel)
        case run(RunDetails)
        case storage(StorageDetails)
        case folder(FolderDetails)

        var id: String {
            switch self {
            case .newPreset(let startsWithPhotos): startsWithPhotos ? "new photos" : "new"
            case .edit(let model): "edit \(model.id)"
            case .connect: "connect"
            case .preview(let model): "preview \(ObjectIdentifier(model))"
            case .restore(let model): "restore \(ObjectIdentifier(model))"
            case .cleanup(let model): "cleanup \(ObjectIdentifier(model))"
            case .run(let details): "run \(ObjectIdentifier(details))"
            case .storage(let details): "storage \(ObjectIdentifier(details))"
            case .folder(let details): "folder \(ObjectIdentifier(details))"
            }
        }
    }

    var selection: Preset.ID? { didSet { if selection != nil { showsStatistics = false } } }
    /// The page about all presets, in place of one of them.
    var showsStatistics = false { didSet { if showsStatistics { selection = nil } } }
    var tab = Tab.overview
    var sheet: Sheet?
    var settings = PageHistory(SettingsPage.general)
    /// A backup that the user wants although a condition is not met.
    var skipping: (model: PresetModel, condition: Autopilot.Waiting)?
    @ObservationIgnored var autopilot: Autopilot?

    enum WindowID: String { case main, settings, onboarding }

    /// Only a view can open a window, so the menu bar item lends its way to do that.
    @ObservationIgnored var openWindow: ((WindowID) -> Void)? { didSet { if let wanted { show(wanted) } } }
    @ObservationIgnored private var wanted: WindowID?
    @ObservationIgnored private var visible: Set<WindowID> = []
    @ObservationIgnored var isTerminating = false
    private(set) var welcomeSession = UUID()
    private static let welcomeFinishedKey = "OnboardingFinished"

    func showWindow() { show(.main) }

    func showEntryWindow(for app: AppModel) {
        if UserDefaults.standard.bool(forKey: Self.welcomeFinishedKey) || app.hasPresetFiles {
            showWindow()
        } else if visible.contains(.onboarding) || wanted == .onboarding {
            show(.onboarding)
        } else {
            showWelcome()
        }
    }

    func showWelcome() {
        welcomeSession = UUID()
        show(.onboarding)
    }

    func finishWelcome(opening sheet: Sheet?) {
        guard !isTerminating else { return }
        UserDefaults.standard.set(true, forKey: Self.welcomeFinishedKey)
        if let sheet { self.sheet = sheet }
        showWindow()
    }

    func showSettings(_ page: SettingsPage? = nil) {
        if let page { settings.show(page) }
        show(.settings)
    }

    private func show(_ window: WindowID) {
        guard let openWindow else { return wanted = window }
        wanted = nil
        NSApp.setActivationPolicy(.regular)
        openWindow(window)
        NSApp.activate()
    }

    /// Glider is only in the Dock while it has a window.
    func window(_ window: WindowID, isVisible: Bool) {
        if isVisible { visible.insert(window) } else { visible.remove(window) }
        NSApp.setActivationPolicy(visible.isEmpty ? .accessory : .regular)
    }

    /// The first backup starts from a preview, so nobody copies the wrong folders for hours.
    func backUp(_ model: PresetModel, in app: AppModel) {
        guard model.hasBackup else {
            preview(model, in: app)
            return showWindow()
        }
        Task {
            guard let condition = await autopilot?.unmetCondition(of: model) else { return app.startBackup(model) }
            skipping = (model, condition)
            showWindow()
        }
    }

    func preview(_ model: PresetModel, in app: AppModel, approving hold: PresetModel.Hold? = nil) {
        selection = model.id
        sheet = .preview(PreviewModel(model, in: app, approving: hold))
    }
}

struct AppCommands: Commands {
    let app: AppModel
    let navigation: Navigation
    let updates: Updates

    private var model: PresetModel? { app.model(navigation.selection) }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Glider") { navigation.showSettings(.about) }
            if updates.isSupported { Button("Check for Updates…") { updates.check() }.disabled(updates.isWaiting) }
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { navigation.showSettings() }.keyboardShortcut(",")
        }
        CommandGroup(replacing: .newItem) {
            Button("New Preset…") { navigation.sheet = .newPreset() }.keyboardShortcut("n")
            Button("Connect Existing Backup…") { navigation.sheet = .connect }
        }
        CommandGroup(after: .help) {
            Button("Welcome to Glider") { navigation.showWelcome() }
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
            ForEach(Array(Navigation.Tab.allCases.enumerated()), id: \.offset) { index, tab in
                Button(tab.title) { navigation.tab = tab }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                    .disabled(model.map { !Navigation.Tab.all(for: $0).contains(tab) } ?? true)
            }
            Button("Statistics") { navigation.showsStatistics = true }
                .keyboardShortcut("5")
                .disabled(app.presets.isEmpty)
            Divider()
        }
    }
}

extension Navigation.Tab {
    var title: LocalizedStringResource {
        switch self {
        case .overview: "Overview"
        case .restore: "Restore"
        case .exclusions: "Exclusions"
        case .automation: "Automation"
        }
    }
}
