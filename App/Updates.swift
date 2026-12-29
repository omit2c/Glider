import GliderState
import Sparkle
import SwiftUI

/// Keeps Glider up to date with Sparkle. Only released copies do that: one that was built from source has no address
/// to look for updates.
///
/// An update that the daily check finds never opens a window. It shows up as a button in the sidebar and in the menu
/// bar, and Sparkle takes over once the user clicks it.
@MainActor @Observable final class Updates: NSObject {
    static let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""

    /// The newer version that Glider knows of.
    private(set) var available: String?
    /// The user has said yes, but something is still running.
    private(set) var isWaiting = false
    private(set) var isAutomatic = false
    private(set) var lastCheck: Date?

    let isSupported = !(Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? "").isEmpty
    private let app: AppModel
    private let navigation: Navigation
    @ObservationIgnored private var controller: SPUStandardUpdaterController?

    init(_ app: AppModel, _ navigation: Navigation) { (self.app, self.navigation) = (app, navigation) }

    func start() {
        guard isSupported else { return }
        available = Remembered.version
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        refresh()
    }

    /// Shows the update that is there, or looks for one.
    func check() {
        // From the menu bar, the window would open behind other apps.
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    func setAutomatic(_ isOn: Bool) {
        controller?.updater.automaticallyChecksForUpdates = isOn
        refresh()
    }

    /// Sparkle asks this question, too, when Glider is opened for the second time.
    func refresh() {
        isAutomatic = controller?.updater.automaticallyChecksForUpdates ?? false
        lastCheck = controller?.updater.lastUpdateCheckDate
    }

    private func found(_ item: SUAppcastItem?) {
        withAnimation { available = item?.displayVersionString }
        Remembered.set(item)
    }

    /// Sparkle looks once a day. Without this, the button would be missing until then whenever Glider is opened again.
    private enum Remembered {
        private static let key = "AvailableUpdate"

        static var version: String? {
            guard let saved = UserDefaults.standard.dictionary(forKey: key) as? [String: String],
                  let build = saved["build"], let mine = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                  SUStandardVersionComparator.default.compareVersion(mine, toVersion: build) == .orderedAscending else { return nil }
            return saved["version"]
        }

        static func set(_ item: SUAppcastItem?) {
            UserDefaults.standard.set(item.map { ["build": $0.versionString, "version": $0.displayVersionString] }, forKey: key)
        }
    }
}

extension Updates: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) { found(item) }
    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) { found(nil) }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip { found(nil) }
    }

    /// Never interrupts a backup, a restore or a check.
    func updater(
        _ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock install: @escaping () -> Void
    ) -> Bool {
        guard app.isWorking else { return false }
        withAnimation { isWaiting = true }
        // Sparkle would leave its window open, with a button that no longer does anything.
        let sparkle = Bundle(for: SPUUpdater.self)
        for window in NSApp.windows where window.windowController.map({ Bundle(for: type(of: $0)) == sparkle }) == true { window.orderOut(nil) }
        navigation.showWindow()
        Task {
            await app.idle()
            install()
        }
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor check: SPUUpdateCheck, error: (any Error)?) {
        isWaiting = false
        refresh()
    }
}

extension Updates: @MainActor SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool { false }
}

/// At the bottom of the sidebar, but only while there is an update.
struct UpdateButton: View {
    @Environment(Updates.self) private var updates

    var body: some View {
        Group {
            if updates.isWaiting {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ready to Update")
                        Text("Restarts when nothing is running").font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "clock").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if let version = updates.available {
                Button { updates.check() } label: {
                    Label {
                        Text("Update Available")
                    } icon: {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
                    }
                }
                .glassButtons()
                .help("Glider \(version) is available. You have \(Updates.current).")
                .accessibilityValue(Text("Glider \(version)"))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }
}
