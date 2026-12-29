import GliderEngine
import GliderState
import SwiftUI

struct ExclusionsTab: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel
    @State private var excluded: CleanupPlan?

    /// Everything that changes what is left out.
    private struct Rules: Hashable {
        var profiles: [RuleProfile]
        var ids: [String]
        var rules: [Rule]
        var exceptions: [RelativePath]
        var runs: Int
    }

    var body: some View {
        Form {
            if !model.suggestions.isEmpty {
                Section("Recommended") { SuggestionList(model: model) }
            }
            if let excluded, excluded.total.files > 0 {
                Section {
                    LabeledContent {
                        Button("Remove From Backup…") { navigation.sheet = .cleanup(CleanupModel(.excludedFiles, of: model, in: app)) }
                            .disabled(model.isBusy)
                    } label: {
                        Text("Excluded, but still in the backup")
                        Text(Texts.total(excluded.total))
                    }
                }
            }
            profiles
            rules
            paths("Always Back Up", "Back up these items even if a rule excludes them.", model.preset.exceptions, add: true) { path in
                app.change(model) { $0.exceptions.removeAll { $0 == path } }
            }
            paths("Accepted Omissions", "These files may be missing without making a backup incomplete.", model.preset.acceptedOmissions) { path in
                app.change(model) { $0.acceptedOmissions.removeAll { $0 == path } }
            }
            paths("Ignored Recommendations", "Glider backs up these folders and does not ask about them again.", model.preset.ignoredSuggestions) { path in
                app.change(model) { $0.ignoredSuggestions.removeAll { $0 == path } }
            }
            if model.isBusy {
                Notice("Changes apply to the next backup.", .info).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: Rules(
            profiles: app.profiles, ids: model.preset.profileIDs, rules: model.preset.rules, exceptions: model.preset.exceptions, runs: model.runs.count
        )) {
            excluded = model.hasBackup ? try? await app.planCleanup(app.excludedFiles(of: model), of: model) : nil
        }
    }

    private var profiles: some View {
        Section {
            ForEach(app.profiles) { profile in
                Toggle(isOn: Binding {
                    model.preset.profileIDs.contains(profile.id)
                } set: { isOn in
                    app.setProfile(profile.id, isOn: isOn, in: model)
                }) {
                    Text(Texts.title(profile))
                    if !model.preset.profileIDs.contains(profile.id) {
                        Text(profile.rules.prefix(6).map { Texts.short($0.kind) }.joined(separator: ", ") + (profile.rules.count > 6 ? "…" : ""))
                    } else if !profile.rules.contains(where: \.isEnabled) {
                        Text("Choose what to leave out:")
                    }
                }
                if model.preset.profileIDs.contains(profile.id) {
                    RuleList(rules: Binding { profile.rules } set: { rules in
                        app.save(app.profiles.map { $0.id == profile.id ? RuleProfile(id: $0.id, name: $0.name, rules: rules) : $0 })
                    }, canRemove: { _ in false })
                    .toggleStyle(.checkbox)
                    .padding(.leading, 16)
                }
            }
        } header: {
            Text("Profiles")
        } footer: {
            HStack {
                Text("All presets share the profiles. A rule that you turn on here applies to every preset with this profile.")
                Spacer()
                Button("Edit Profiles…") {
                    let used = app.profiles.first { model.preset.profileIDs.contains($0.id) } ?? app.profiles.first
                    navigation.showSettings(used.map { .profile($0.id) })
                }
            }
        }
    }

    private var rules: some View {
        Section("Rules of This Preset") {
            RuleList(rules: Binding { model.preset.rules } set: { new in app.change(model) { $0.rules = new } })
                .toggleStyle(.checkbox)
            HStack { NewRuleField { rule in app.change(model) { $0.rules.append(rule) } } }
            LabeledContent("Certain files or folders") {
                Button("Choose…") { Task { await choose { path in app.exclude(path, in: model) } } }
            }
        }
    }

    @ViewBuilder private func paths(
        _ title: LocalizedStringKey, _ explanation: LocalizedStringKey, _ paths: [RelativePath], add: Bool = false,
        remove: @escaping (RelativePath) -> Void
    ) -> some View {
        if add || !paths.isEmpty {
            Section {
                ForEach(paths, id: \.self) { path in
                    HStack {
                        PathText(path: path)
                        Spacer()
                        RemoveButton(name: Texts.name(path)) { remove(path) }
                    }
                }
                if add {
                    LabeledContent("Certain files or folders") {
                        Button("Choose…") {
                            Task { await choose { path in app.change(model) { if !$0.exceptions.contains(path) { $0.exceptions.append(path) } } } }
                        }
                    }
                }
            } header: { Text(title) } footer: { Text(explanation) }
        }
    }

    /// Only items inside the folders of this preset make sense.
    private func choose(_ use: (RelativePath) -> Void) async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = String(localized: "Choose")
        panel.directoryURL = model.preset.sources.first?.folder.map { URL(filePath: $0.lastKnownPath) }
        guard let window = NSApp.keyWindow, await panel.beginSheetModal(for: window) == .OK else { return }
        let paths = panel.urls.map { model.preset.path(of: $0) }
        paths.compactMap(\.self).forEach(use)
        if paths.contains(nil) { app.problem = OutsideError() }
    }

    private struct OutsideError: LocalizedError {
        var errorDescription: String? { String(localized: "Choose items inside the folders of this preset.") }
    }
}

extension Texts {
    static func short(_ kind: Rule.Kind) -> String {
        switch kind {
        case .path(let path): name(path)
        case .folderName(let name): name
        case .fileExtension(let text): text.hasPrefix(".") ? text : "." + text
        case .pattern(let text): text
        }
    }
}

struct RuleList: View {
    @Binding var rules: [Rule]
    /// Rules that Glider brings along can only be turned off.
    var canRemove: (Rule) -> Bool = { _ in true }

    var body: some View {
        ForEach(rules) { rule in
            HStack {
                Toggle(isOn: Binding { rule.isEnabled } set: { isOn in
                    if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index].isEnabled = isOn }
                }) { Text(Texts.rule(rule.kind)).lineLimit(1).truncationMode(.middle) }
                if canRemove(rule) {
                    Spacer()
                    RemoveButton(name: Texts.rule(rule.kind)) { rules.removeAll { $0.id == rule.id } }
                }
            }
        }
    }
}

struct NewRuleField: View {
    private enum Kind: Hashable { case folderName, fileExtension, pattern }

    let add: (Rule) -> Void
    @State private var kind = Kind.folderName
    @State private var text = ""

    private var rule: Rule {
        let text = text.trimmingCharacters(in: .whitespaces)
        let new: Rule.Kind = switch kind {
        case .folderName: .folderName(text)
        case .fileExtension: .fileExtension(text)
        case .pattern: .pattern(text)
        }
        return Rule(kind: new)
    }

    var body: some View {
        Picker("Kind of rule", selection: $kind) {
            Text("Folder name").tag(Kind.folderName)
            Text("File extension").tag(Kind.fileExtension)
            Text("Pattern").tag(Kind.pattern)
        }
        .labelsHidden()
        .fixedSize()
        .help("In a pattern, * stands for any text and ? for one character")
        TextField("Value", text: $text, prompt: Text("Example: \(prompt)")).labelsHidden().onSubmit(submit)
        Button("Add", action: submit).disabled(!rule.isValid)
    }

    private var prompt: String {
        switch kind {
        case .folderName: "node_modules"
        case .fileExtension: "log"
        case .pattern: "*.tmp"
        }
    }

    private func submit() {
        guard rule.isValid else { return }
        add(rule)
        text = ""
    }
}
