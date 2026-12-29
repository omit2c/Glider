import GliderEngine
import GliderState
import SwiftUI

/// What is in a folder that Glider recommends to exclude, and which parts of it are probably not needed.
struct FolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    let details: FolderDetails
    @State private var excluding: Item?

    private enum Item {
        case group(FolderContents.Group)
        case folder(FolderContents.Folder)

        var name: String {
            switch self {
            case .group(let group): group.name
            case .folder(let folder): Texts.name(folder.path)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if details.isReading, details.contents != nil {
                    ProgressView().controlSize(.small)
                    Text("Counting again…").foregroundStyle(.secondary)
                } else if details.contents?.isComplete == false {
                    Notice("Some items could not be read, so there may be more.", .warning)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).prominent()
            }
            .padding(16)
        }
        .frame(width: 820, height: 620)
        .task { await details.load() }
        .onExitCommand { dismiss() }
        .confirmationDialog(
            "Exclude “\(excluding?.name ?? "")” from the backup?", isPresented: isPresent($excluding), presenting: excluding
        ) { item in
            switch item {
            case .folder(let folder): Button("Exclude") { exclude(.path(folder.path)) }
            case .group(let group):
                if group.folders.count == 1 {
                    Button("Only This Folder") { exclude(.path(group.folders[0].path)) }
                } else if let rule = group.ruleInside {
                    Button("Only Inside “\(Texts.name(details.path))”") { exclude(rule) }
                }
                Button("Everywhere in This Preset") { exclude(group.ruleEverywhere) }
            }
        } message: { Text(message($0)) }
    }

    private func exclude(_ rule: Rule.Kind) { Task { await details.exclude(rule) } }

    private func message(_ item: Item) -> String {
        var parts: [String] = []
        switch item {
        case .folder(let folder): parts.append(String(localized: "The next backups leave out \(Texts.size(folder.size))."))
        case .group(let group):
            parts.append(String(localized: "The next backups leave out \(Texts.size(group.size))."))
            if group.kind == .finishedApps { parts.append(String(localized: "Check first whether these are the only copies of an app that you still need.")) }
            parts.append(group.folders.count == 1
                ? String(localized: "“Everywhere” also applies to other folders with this name, now and later.")
                : String(localized: "This also applies to such folders that you add later."))
            if group.lookalikes > 0 {
                parts.append(String(localized: "\(group.lookalikes) other folders here have the same name but may be something else. They are left out, too."))
            }
        }
        if details.model.hasBackup { parts.append(String(localized: "Copies that are already in the backup stay until you remove them in the Exclusions tab.")) }
        return parts.joined(separator: " ")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                PathText(path: details.path).font(.headline)
                Spacer()
                if let folder = details.contents?.folder { Text(Texts.size(folder.size)).foregroundStyle(.secondary).monospacedDigit() }
            }
            if let types = details.contents.flatMap({ Texts.types($0.folder) }) { Text(types).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var content: some View {
        if let failure = details.failure {
            ContentUnavailableView("Not Available", systemImage: "exclamationmark.triangle", description: Text(Texts.error(failure)))
        } else if let contents = details.contents {
            if contents.folder.size.files == 0 {
                ContentUnavailableView(
                    "Nothing Left", systemImage: "checkmark.circle", description: Text("The next backup copies nothing from this folder any more."))
            } else {
                list(contents)
            }
        } else {
            ProgressView()
        }
    }

    private func list(_ contents: FolderContents) -> some View {
        List {
            if !contents.groups.isEmpty {
                Section("Probably Not Needed") {
                    ForEach(contents.groups) { group in
                        if group.folders.count == 1 { row(group) } else {
                            DisclosureGroup { ForEach(group.folders) { row($0, name: relativeName($0.path)) } } label: { row(group) }
                        }
                    }
                }
            }
            Section("All Folders") {
                if let folders = contents.folder.folders {
                    OutlineGroup(folders, children: \.folders) { row($0, name: Texts.name($0.path)) }
                }
                if contents.looseFiles.files > 0 {
                    Text("\(contents.looseFiles.files) files are directly in this folder.").foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.inset)
        .disabled(details.isReading)
    }

    private func row(_ group: FolderContents.Group) -> some View {
        HStack {
            ItemIcon(symbol: Texts.symbol(group.kind))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(Texts.title(group.kind))
                    Text(group.folders.count == 1 ? relativeName(group.folders[0].path) : group.name + ", " + String(localized: "\(group.folders.count) folders"))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Text(Texts.explanation(group.kind)).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            SizeColumns(size: group.size)
            Button("Exclude…") { excluding = .group(group) }.glassButtons()
        }
        .padding(.vertical, 3)
        .listRowSeparator(.hidden)
    }

    private func row(_ folder: FolderContents.Folder, name: String) -> some View {
        HStack {
            ItemIcon(symbol: "folder")
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1).truncationMode(.middle).help(folder.path.description)
                if let types = Texts.types(folder) { Text(types).font(.subheadline).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 12)
            SizeColumns(size: folder.size)
            // As wide as the button of a group, so that all numbers are in the same columns.
            ZStack(alignment: .trailing) {
                Button("Exclude…") {}.glassButtons().hidden()
                if folder.canBeExcluded {
                    GlassIcon("Exclude…", symbol: "minus") { excluding = .folder(folder) }
                        .help("Exclude…")
                        .accessibilityLabel(Text("Exclude “\(name)”"))
                }
            }
        }
        .showsInFinder(folder.path, of: details.model.preset) {
            if folder.canBeExcluded { Button("Exclude…") { excluding = .folder(folder) } }
        }
        .listRowSeparator(.hidden)
    }

    /// Everything in the window is in the same folder, so its path would only be in the way.
    private func relativeName(_ path: RelativePath) -> String { String(path.description.dropFirst(details.path.description.count + 1)) }
}

private struct SizeColumns: View {
    let size: FolderContents.Size

    var body: some View {
        HStack(spacing: 8) {
            Text(Texts.files(size.files)).frame(width: 104, alignment: .trailing)
            Text(Texts.bytes(size.bytes)).frame(width: 72, alignment: .trailing)
        }
        .foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
    }
}

extension Texts {
    static func size(_ size: FolderContents.Size) -> String { String(localized: "\(size.files) files, \(bytes(size.bytes))") }

    static func types(_ folder: FolderContents.Folder) -> String? {
        guard !folder.fileExtensions.isEmpty else { return nil }
        return String(localized: "Mostly \(folder.fileExtensions.map { "." + $0 }.formatted(.list(type: .and)))")
    }

    static func title(_ kind: FolderContents.Kind) -> LocalizedStringKey {
        switch kind {
        case .buildOutput: "Build output"
        case .otherCode: "Code from others"
        case .finishedApps: "Finished apps"
        case .logs: "Logs"
        case .caches: "Caches"
        }
    }

    static func explanation(_ kind: FolderContents.Kind) -> LocalizedStringKey {
        switch kind {
        case .buildOutput: "A build can create it again"
        case .otherCode: "Can usually be downloaded again"
        case .finishedApps: "May be the only copies of older versions"
        case .logs: "Written by programs while they run"
        case .caches: "Programs fill them again by themselves"
        }
    }

    static func symbol(_ kind: FolderContents.Kind) -> String {
        switch kind {
        case .buildOutput: "hammer"
        case .otherCode: "shippingbox"
        case .finishedApps: "app"
        case .logs: "text.alignleft"
        case .caches: "arrow.triangle.2.circlepath"
        }
    }
}
