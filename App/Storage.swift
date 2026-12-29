import GliderEngine
import GliderState
import SwiftUI

/// How full the destination is, and what this backup has to do with it.
struct StorageSection: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    private struct State: Hashable {
        let id: Preset.ID, isBusy: Bool
    }

    var body: some View {
        if model.hasBackup {
            Section("Storage") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            if let space = model.space?.space {
                                Text("\(Texts.bytes(space.free)) free of \(Texts.bytes(space.total))")
                            } else {
                                Text("Glider looks how much space is left once the destination is there.")
                            }
                            if let date = model.space?.date, date < .now - 3600 {
                                Text("As of \(Texts.recent(date, inSentence: true))").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Show Details…") { navigation.sheet = .storage(StorageDetails(of: model, in: app)) }
                    }
                    if let totals = model.storage { CapacityBar(totals: totals, space: model.space?.space) }
                }
                .padding(.vertical, 4)
            }
            .task(id: State(id: model.id, isBusy: model.isBusy)) {
                if !model.isBusy { await app.loadStorage(of: model) }
            }
        }
    }
}

/// Says early that the destination is getting full, and what helps.
struct SpaceWarning: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        if let warning = model.spaceWarning {
            Section {
                Notice(verbatim: Texts.space(warning, free: model.space?.space.free ?? 0), .warning)
                LabeledContent {
                    Button("Show Details…") { navigation.sheet = .storage(StorageDetails(of: model, in: app)) }
                } label: {
                    Text("Make room before backups fail")
                    Text(model.isPhotos ? "Choose a larger destination, or remove what you do not need any more." : model.preset.strategy == .versioned
                        ? "Exclude folders you do not need, or keep earlier versions for a shorter time."
                        : "Exclude folders you do not need, or remove deleted files from the backup.")
                }
            }
        }
    }
}

/// The whole volume as a bar, with this backup in the color of the app and everything else in gray.
private struct CapacityBar: View {
    let totals: StorageUse.Totals
    let space: VolumeSpace?

    private struct Part: Identifiable {
        let id: Int
        let title: LocalizedStringKey
        let bytes: Int64
        let color: Color
    }

    var body: some View {
        let parts = parts, sum = max(parts.reduce(0) { $0 + $1.bytes }, 1), shown = parts.filter { $0.bytes > 0 }
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { area in
                HStack(spacing: Self.gap) {
                    ForEach(shown) { part in
                        // Still visible if it is tiny. The widest part gives way.
                        part.color.frame(width: part.bytes == shown.map(\.bytes).max()
                            ? nil : max(3, (area.size.width - Self.gap * CGFloat(shown.count - 1)) * Double(part.bytes) / Double(sum)))
                    }
                }
            }
            .frame(height: 12)
            .clipShape(.rect(cornerRadius: 4))
            .accessibilityHidden(true)
            HStack(alignment: .top, spacing: 20) {
                ForEach(parts) { part in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Circle().fill(part.color).frame(width: 8, height: 8).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(part.title).foregroundStyle(.secondary)
                            Text(Texts.bytes(part.bytes)).monospacedDigit()
                        }
                        .font(.subheadline)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private static let gap: CGFloat = 2

    private var parts: [Part] {
        var parts = [
            Part(id: 0, title: "Current files", bytes: totals.current.bytes, color: .accentColor),
            Part(id: 1, title: "Earlier versions", bytes: totals.earlier.bytes, color: .accentColor.opacity(0.45)),
        ]
        if let space {
            // A server that compresses can hold more than it seems to use.
            parts.append(Part(id: 2, title: "Everything else", bytes: max(0, space.total - space.free - totals.bytes), color: Color(.systemGray).opacity(0.6)))
            parts.append(Part(id: 3, title: "Free", bytes: space.free, color: Color(.quaternaryLabelColor)))
        }
        return parts
    }
}

struct StorageSheet: View {
    private enum Category: CaseIterable { case folders, files }

    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let details: StorageDetails
    @State private var selection: Category?
    @State private var excluding: (path: RelativePath, bytes: Int64)?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Storage of “\(details.model.preset.name)”").font(.headline).lineLimit(1)
                    Spacer()
                    if let space = details.model.space?.space {
                        Text("\(Texts.bytes(space.free)) free of \(Texts.bytes(space.total))").foregroundStyle(.secondary)
                    }
                }
                if let use = details.use { CapacityBar(totals: use.totals, space: details.model.space?.space) }
            }
            .padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).prominent()
            }
            .padding(16)
        }
        .frame(width: 820, height: 620)
        .task { await details.load() }
        .onExitCommand { dismiss() }
        .confirmationDialog(
            "Exclude “\(excluding.map { Texts.name($0.path) } ?? "")” from the backup?", isPresented: isPresent($excluding), presenting: excluding
        ) { item in
            Button("Exclude") { details.exclude(item.path) }
            // Nothing can be removed while a backup runs.
            if !details.model.isBusy {
                Button("Exclude and Remove Copies…") {
                    details.exclude(item.path)
                    navigation.sheet = .cleanup(CleanupModel(.excludedFiles, of: details.model, in: app))
                }
            }
        } message: { item in
            Text("The next backups leave it out. Its copies take up \(Texts.bytes(item.bytes)) and stay until you remove them.")
        }
    }

    @ViewBuilder private var content: some View {
        if let failure = details.failure {
            ContentUnavailableView("Not Available", systemImage: "exclamationmark.triangle", description: Text(Texts.error(failure)))
        } else if let use = details.use {
            if use.files.isEmpty {
                ContentUnavailableView("Empty Backup", systemImage: "folder")
            } else {
                CategoryList(Category.allCases, counts: [:], selection: $selection) { category in
                    switch category {
                    case .folders: ("Folders", "folder")
                    case .files: ("Largest Files", "doc")
                    }
                } rows: { category in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(details.model.isPhotos ? "What takes up the most space in the backup, with all versions." : category == .folders
                            ? "What each folder takes up in the backup, with all versions. Right-click a folder to exclude it."
                            : "The files that take up the most space in the backup, with all versions. Right-click a file to exclude it.")
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        Divider()
                        list(category, use)
                    }
                }
            }
        } else {
            ProgressView()
        }
    }

    @ViewBuilder private func list(_ category: Category, _ use: StorageUse) -> some View {
        Group {
            switch category {
            case .folders:
                List(use.folders, children: \.folders) { folder in
                    row(folder.path, isFolder: true, bytes: folder.totals.bytes, of: use, note: folder.totals.earlier.bytes > 0
                        ? String(localized: "\(Texts.bytes(folder.totals.earlier.bytes)) of it in earlier versions") : nil) {
                        Text(Texts.name(folder.path)).lineLimit(1).truncationMode(.middle)
                    }
                }
            case .files:
                List(use.files) { file in
                    row(file.path, isFolder: false, bytes: file.bytes, of: use, note: note(file)) { PathText(path: file.path) }
                }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }

    private func note(_ file: StorageUse.File) -> String? {
        let parts = [
            file.isDeleted ? String(localized: "Deleted on this Mac") : nil,
            file.versions > 1 ? String(localized: "\(file.versions) versions") : nil,
        ].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func row(_ path: RelativePath, isFolder: Bool, bytes: Int64, of use: StorageUse, note: String?, @ViewBuilder name: () -> some View) -> some View {
        let notes = [details.isExcluded(path, isFolder: isFolder) ? String(localized: "Excluded") : nil, note].compactMap(\.self)
        return HStack {
            ItemIcon(symbol: isFolder ? "folder" : "doc")
            VStack(alignment: .leading, spacing: 2) {
                name()
                if !notes.isEmpty { Text(notes.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 12)
            ShareBar(share: Double(bytes) / Double(max(use.totals.bytes, 1)))
            Text(Texts.bytes(bytes)).foregroundStyle(.secondary).monospacedDigit().frame(width: 76, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .showsInFinder(path, of: details.model.preset) {
            if details.canExclude(path, isFolder: isFolder) { Button("Exclude…") { excluding = (path, bytes) } }
        }
        .listRowSeparator(.hidden)
    }
}

/// How much of the backup one line is.
private struct ShareBar: View {
    @Environment(\.backgroundProminence) private var background
    let share: Double

    var body: some View {
        Capsule().fill(.quaternary).frame(width: 72, height: 4)
            .overlay(alignment: .leading) {
                Capsule().fill(background == .increased ? Color.white : .accentColor).frame(width: max(2, 72 * min(share, 1)))
            }
            .help(share.formatted(.percent.precision(.fractionLength(share < 0.1 ? 1 : 0))))
            .accessibilityHidden(true)
    }
}
