import GliderEngine
import GliderState
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Profiles", systemImage: "line.3.horizontal.decrease.circle") { ProfileSettings() }
        }
        .frame(width: 640, height: 460)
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
