import GliderEngine
import GliderState
import ServiceManagement
import SwiftUI

enum SettingsPage: Hashable { case general, profile(RuleProfile.ID) }

/// Looks like System Settings: pages on the left, their settings on the right.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    @State private var search = ""
    @FocusState private var isListFocused: Bool

    private var page: SettingsPage { navigation.settings.page }

    var body: some View {
        NavigationSplitView {
            sidebar
                .glassButtons()
                .navigationSplitViewColumnWidth(min: 210, ideal: 225, max: 280)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
                .glassButtons()
                .toolbar {
                    ToolbarItemGroup(placement: .navigation) {
                        Button("Back", systemImage: "chevron.left") { navigation.settings.goBack() }
                            .keyboardShortcut("[")
                            .disabled(!navigation.settings.canGoBack)
                        Button("Forward", systemImage: "chevron.right") { navigation.settings.goForward() }
                            .keyboardShortcut("]")
                            .disabled(!navigation.settings.canGoForward)
                    }
                }
        }
        .frame(minWidth: 700, minHeight: 440)
        .onAppear { navigation.window(.settings, isVisible: true) }
        .onDisappear { navigation.window(.settings, isVisible: false) }
    }

    private var sidebar: some View {
        let profiles = app.profiles.filter { matches([$0.name] + $0.rules.map { Texts.short($0.kind) }) }
        let hasGeneral = matches(GeneralSettings.names)
        return List(selection: Binding<SettingsPage?> { page } set: { if let new = $0 { navigation.settings.show(new) } }) {
            if hasGeneral {
                PageLabel(name: String(localized: "General"), symbol: "gearshape.fill", color: .gray).tag(SettingsPage.general)
            }
            if !profiles.isEmpty {
                Section("Exclusion Profiles") {
                    ForEach(profiles) { profile in
                        let style = PageStyle(profile.id)
                        PageLabel(name: Texts.title(profile), symbol: style.symbol, color: style.color).tag(SettingsPage.profile(profile.id))
                    }
                }
            }
        }
        .focused($isListFocused)
        .defaultFocus($isListFocused, true)
        .onAppear { isListFocused = true }
        .searchable(text: $search, placement: .sidebar, prompt: "Search")
        .overlay { if !hasGeneral, profiles.isEmpty { ContentUnavailableView.search(text: search) } }
        .safeAreaInset(edge: .bottom) {
            Button("New Profile", systemImage: "plus") {
                let new = RuleProfile(name: String(localized: "New Profile"), rules: [])
                app.save(app.profiles + [new])
                search = ""
                navigation.settings.show(.profile(new.id))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
    }

    @ViewBuilder private var detail: some View {
        switch page {
        case .general:
            GeneralSettings().navigationTitle("General")
        case .profile(let id):
            if let profile = app.profiles.first(where: { $0.id == id }) {
                ProfileSettings(profile: profile).id(id).navigationTitle(Texts.title(profile))
            } else {
                ContentUnavailableView("Select a Profile", systemImage: "line.3.horizontal.decrease.circle").navigationTitle("Settings")
            }
        }
    }

    private func matches(_ names: [String]) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || names.contains { $0.localizedStandardContains(text) }
    }
}

private struct PageStyle {
    let symbol: String
    let color: Color

    init(_ id: RuleProfile.ID) {
        (symbol, color) = switch id {
        case RuleProfile.development.id: ("curlybraces", .green)
        case RuleProfile.xcode.id: ("hammer.fill", .indigo)
        case RuleProfile.python.id: ("terminal.fill", .teal)
        case RuleProfile.temporaryFiles.id: ("clock.fill", .orange)
        case RuleProfile.macOS.id: ("desktopcomputer", Color(white: 0.35))
        default: ("folder.fill", .purple)
        }
    }
}

private struct PageLabel: View {
    let name: String
    let symbol: String
    let color: Color

    var body: some View {
        Label {
            Text(name).lineLimit(1)
        } icon: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(color.gradient, in: .rect(cornerRadius: 5, style: .continuous))
        }
    }
}

private struct GeneralSettings: View {
    /// What the search finds on this page.
    static var names: [String] {
        [String(localized: "General"), String(localized: "Open Glider at login"), String(localized: "Permissions"),
         String(localized: "Notifications"), String(localized: "Name of the Wi-Fi network"),
         String(localized: "Updates"), String(localized: "Check for updates automatically")]
    }

    @Environment(AutomationServices.self) private var services
    @Environment(Updates.self) private var updates

    var body: some View {
        let loginItem = services.loginItem, notifications = services.notifications, monitor = services.monitor
        Form {
            Section("Startup") {
                Toggle(isOn: Binding { loginItem.isOn } set: { loginItem.set($0) }) {
                    Text("Open Glider at login")
                    Text("Glider then waits in the menu bar without a window. It only backs up while it is open.")
                }
                if loginItem.status == .requiresApproval {
                    LabeledContent("macOS has turned this off for Glider.") {
                        Button("Open System Settings") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
                if let failure = loginItem.failure { Notice(verbatim: failure, .failure) }
            }
            Section("Permissions") {
                LabeledContent {
                    Permission(status: notifications.status) { notifications.ask() } openSettings: {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                    }
                } label: {
                    Text("Notifications")
                    Text("Glider tells you when a backup fails or needs a decision. Otherwise only the menu bar shows it.")
                }
                LabeledContent {
                    Permission(status: monitor.locationStatus) { services.askForWiFiNames() } openSettings: { services.askForWiFiNames() }
                } label: {
                    Text("Name of the Wi-Fi network")
                    Text("Only for presets that run in certain networks. macOS calls this permission Location Services.")
                }
            }
            Section("Updates") {
                if updates.isSupported {
                    Toggle(isOn: Binding { updates.isAutomatic } set: { updates.setAutomatic($0) }) {
                        Text("Check for updates automatically")
                        Text("Once a day. Glider sends nothing about your Mac or your files, and asks before it installs anything.")
                    }
                }
                LabeledContent {
                    if updates.isSupported { Button("Check Now") { updates.check() }.disabled(updates.isWaiting) }
                } label: {
                    Text("Glider \(Updates.current)")
                    if !updates.isSupported { Text("This copy was built from source, so it does not update itself.") }
                }
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
        // The answers can change in System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await refresh() } }
    }

    private func refresh() async {
        services.loginItem.refresh()
        updates.refresh()
        await services.notifications.refresh()
    }
}

enum PermissionStatus { case open, allowed, denied }

private struct Permission: View {
    let status: PermissionStatus
    let ask: () -> Void
    let openSettings: () -> Void

    var body: some View {
        switch status {
        case .open: Button("Allow…", action: ask)
        case .allowed: Notice("Allowed", .success)
        case .denied: Button("Open System Settings", action: openSettings)
        }
    }
}

private struct ProfileSettings: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let profile: RuleProfile
    @State private var isDeleting = false

    private var isBuiltIn: Bool { RuleProfile.builtIn.contains { $0.id == profile.id } }

    var body: some View {
        let users = app.presets(using: profile.id).map(\.preset.name)
        Form {
            if !isBuiltIn {
                Section {
                    TextField("Name", text: Binding { profile.name } set: { name in change { $0.name = name } })
                }
            }
            Section {
                RuleList(rules: Binding { profile.rules } set: { rules in change { $0.rules = rules } }) {
                    !$0.id.hasPrefix(profile.id + ".")
                }
                HStack { NewRuleField { rule in change { $0.rules.append(rule) } } }
            } header: {
                Text("Leave Out")
            } footer: {
                Text(users.isEmpty
                    ? String(localized: "No preset uses this profile. Turn it on under Exclusions.")
                    : String(localized: "Used by \(users.formatted(.list(type: .and))). Changes apply to the next backup."))
            }
            if !isBuiltIn {
                Section {
                    LabeledContent("Delete this profile") {
                        Button("Delete…", role: .destructive) { isDeleting = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Delete “\(Texts.title(profile))”?", isPresented: $isDeleting) {
            Button("Delete", role: .destructive) {
                navigation.settings.remove(.profile(profile.id), showing: .general)
                app.save(app.profiles.filter { $0.id != profile.id })
            }
        } message: {
            Text(users.isEmpty
                ? String(localized: "No preset uses this profile.")
                : String(localized: "Used by \(users.formatted(.list(type: .and))). The next backup includes what this profile leaves out."))
        }
    }

    private func change(_ body: (inout RuleProfile) -> Void) {
        guard let index = app.profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var profiles = app.profiles
        body(&profiles[index])
        app.save(profiles)
    }
}

extension Texts {
    static func title(_ profile: RuleProfile) -> String {
        profile.name.isEmpty ? String(localized: "Untitled") : profile.name
    }
}
