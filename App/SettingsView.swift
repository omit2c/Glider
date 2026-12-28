import GliderEngine
import GliderState
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Profiles", systemImage: "line.3.horizontal.decrease.circle") { ProfileSettings() }
        }
        .frame(width: 640, height: 460)
    }
}

private struct GeneralSettings: View {
    @Environment(AutomationServices.self) private var services

    var body: some View {
        let loginItem = services.loginItem
        Form {
            Section {
                Toggle("Open Glider at login", isOn: Binding { loginItem.isOn } set: { loginItem.set($0) })
                if loginItem.status == .requiresApproval {
                    LabeledContent("macOS has turned this off for Glider.") {
                        Button("Open System Settings") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
                if let failure = loginItem.failure { Text(failure).foregroundStyle(.secondary) }
            } footer: {
                Text("Glider then waits in the menu bar without a window. It only backs up while it is open.")
            }
            if services.notifications.isDenied {
                Section {
                    LabeledContent("Glider may not show notifications, so failures are only visible in the menu bar.") {
                        Button("Open System Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task {
            loginItem.refresh()
            await services.notifications.refresh()
        }
    }
}

private struct ProfileSettings: View {
    @Environment(AppModel.self) private var app
    @State private var selection: RuleProfile.ID?

    private var index: Int? { app.profiles.firstIndex { $0.id == selection } }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                List(app.profiles, selection: $selection) { Text($0.name) }
                Divider()
                HStack {
                    Button("Add", systemImage: "plus") {
                        let new = RuleProfile(name: String(localized: "New Profile"), rules: [])
                        app.save(app.profiles + [new])
                        selection = new.id
                    }
                    Button("Remove", systemImage: "minus") { app.save(app.profiles.filter { $0.id != selection }) }
                        .disabled(selection.map(Self.isBuiltIn) ?? true)
                    Spacer()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .padding(8)
            }
            .frame(minWidth: 170, idealWidth: 180, maxWidth: 240)
            if let index {
                let profile = app.profiles[index]
                Form {
                    if !Self.isBuiltIn(profile.id) {
                        TextField("Name", text: Binding { profile.name } set: { name in change { $0.name = name } })
                    }
                    Section {
                        RuleList(rules: Binding { profile.rules } set: { rules in change { $0.rules = rules } }) {
                            !$0.id.hasPrefix(profile.id + ".")
                        }
                        HStack { NewRuleField { rule in change { $0.rules.append(rule) } } }
                    } header: {
                        Text("Leave Out")
                    } footer: {
                        let users = app.presets(using: profile.id).map(\.preset.name)
                        Text(users.isEmpty
                            ? String(localized: "No preset uses this profile. Turn it on under Exclusions.")
                            : String(localized: "Used by \(users.formatted(.list(type: .and))). Changes apply to the next backup."))
                    }
                }
                .formStyle(.grouped)
                .frame(minWidth: 380, maxWidth: .infinity)
            } else {
                ContentUnavailableView("Select a Profile", systemImage: "line.3.horizontal.decrease.circle")
                    .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { selection = selection ?? app.profiles.first?.id }
    }

    private static func isBuiltIn(_ id: RuleProfile.ID) -> Bool { RuleProfile.builtIn.contains { $0.id == id } }

    private func change(_ body: (inout RuleProfile) -> Void) {
        guard let index else { return }
        var profiles = app.profiles
        body(&profiles[index])
        app.save(profiles)
    }
}
