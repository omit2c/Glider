import GliderEngine
import GliderState
import SwiftUI

struct MainWindow: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    @State private var removing: PresetModel?

    var body: some View {
        @Bindable var navigation = navigation
        NavigationSplitView {
            List(selection: $navigation.selection) {
                ForEach(app.presets) { model in
                    PresetRow(model: model).contextMenu { menu(for: model) }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
            .onDeleteCommand { removing = app.model(navigation.selection).flatMap { $0.isBusy ? nil : $0 } }
            .toolbar {
                ToolbarItem {
                    Menu("Add", systemImage: "plus") {
                        Button("New Preset…") { navigation.sheet = .newPreset() }
                        Button("Connect Existing Backup…") { navigation.sheet = .connect }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    UnreadablePresets()
                    HStack(spacing: 0) {
                        UpdateButton()
                        if !app.presets.isEmpty { StatisticsButton() }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        } detail: {
            if let model = app.model(navigation.selection) {
                PresetView(model: model).id(model.id)
            } else if navigation.showsStatistics, !app.presets.isEmpty {
                StatisticsPage()
            } else if app.presets.isEmpty {
                ContentUnavailableView {
                    Label("No Presets", systemImage: "externaldrive")
                } description: {
                    Text("A preset says what to back up, where to and how.")
                } actions: {
                    Button("New Preset…") { navigation.sheet = .newPreset() }.prominent()
                    Button("Connect Existing Backup…") { navigation.sheet = .connect }
                }
                .glassButtons()
            } else {
                ContentUnavailableView("Select a Preset", systemImage: "externaldrive")
            }
        }
        // Narrower, the tabs would disappear from the toolbar.
        .frame(minWidth: 900, minHeight: 480)
        .sheet(item: $navigation.sheet) { sheet in
            Group {
                switch sheet {
                case .newPreset(let startsWithPhotos): PresetEditor(model: nil, startsWithPhotos: startsWithPhotos)
                case .edit(let model): PresetEditor(model: model)
                case .connect: ConnectSheet()
                case .preview(let preview): PreviewSheet(preview: preview)
                case .restore(let restore): RestoreSheet(restore: restore)
                case .cleanup(let cleanup): CleanupSheet(cleanup: cleanup)
                case .run(let details): RunSheet(details: details)
                case .storage(let details): StorageSheet(details: details)
                case .folder(let details): FolderSheet(details: details)
                }
            }
            .glassButtons()
        }
        .confirmationDialog(
            "Remove the preset “\(removing?.preset.name ?? "")”?", isPresented: isPresent($removing), presenting: removing
        ) { model in
            Button("Remove Preset", role: .destructive) { remove(model) }
        } message: { model in
            Text(model.hasBackup
                ? "The backups at the destination stay. You can connect them again later."
                : "There are no backups of this preset yet.")
        }
        .confirmationDialog(
            "Back up anyway?", isPresented: Binding { navigation.skipping != nil } set: { if !$0 { navigation.skipping = nil } },
            presenting: navigation.skipping?.model
        ) { model in
            Button("Back Up Anyway") { app.startBackup(model) }
        } message: { _ in
            if let condition = navigation.skipping?.condition {
                Text("\(Texts.condition(condition)) This one time, Glider can back up in spite of that.")
            }
        }
        .modifier(ClosedAppAlert())
        .alert("Something went wrong", isPresented: Binding { app.problem != nil } set: { if !$0 { app.problem = nil } }) {
        } message: {
            Text(app.problem.map(Texts.error) ?? "")
        }
        .onAppear { navigation.window(.main, isVisible: true) }
        .onDisappear { navigation.window(.main, isVisible: false) }
    }

    @ViewBuilder private func menu(for model: PresetModel) -> some View {
        Button("Back Up Now") { navigation.backUp(model, in: app) }.disabled(model.isBusy || model.preset.sources.isEmpty)
        Button("Edit…") { navigation.sheet = .edit(model) }.disabled(model.isBusy)
        Button("Duplicate") {
            do {
                navigation.selection = try app.duplicate(model, name: String(localized: "\(model.preset.name) copy")).id
            } catch { app.problem = error }
        }
        Divider()
        Button("Remove…", role: .destructive) { removing = model }.disabled(model.isBusy)
    }

    private func remove(_ model: PresetModel) {
        do {
            try app.remove(model)
            if !navigation.showsStatistics || app.presets.isEmpty { navigation.selection = app.presets.first?.id }
        } catch { app.problem = error }
    }
}

/// Turns an optional into the switch of a dialog.
@MainActor func isPresent<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
    Binding { value.wrappedValue != nil } set: { if !$0 { value.wrappedValue = nil } }
}

private struct PresetRow: View {
    let model: PresetModel

    var body: some View {
        HStack(spacing: 8) {
            StatusIcon(status: model.status).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.preset.name).lineLimit(1)
                Text(Texts.summary(of: model)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

struct StatusIcon: View {
    @Environment(\.backgroundProminence) private var background
    let status: PresetModel.Status

    var body: some View {
        switch status {
        case .working: ProgressView().controlSize(.small).accessibilityLabel(Text("Working"))
        case .queued: icon("clock", .secondary, "Waiting")
        case .neverRun: icon("circle.dashed", .secondary, "Never backed up")
        case .complete: icon("checkmark.circle.fill", .green, "Complete")
        case .needsAttention: icon("exclamationmark.triangle.fill", .orange, "Needs attention")
        case .failed: icon("xmark.octagon.fill", .red, "Failed")
        case .stopped: icon("stop.circle", .secondary, "Stopped")
        }
    }

    private func icon(_ symbol: String, _ color: Color, _ label: LocalizedStringKey) -> some View {
        // Colors do not show on the accent color of a selected row.
        Image(systemName: symbol).foregroundStyle(background == .increased ? .white : color).accessibilityLabel(Text(label))
    }
}

private struct StatisticsButton: View {
    @Environment(Navigation.self) private var navigation

    var body: some View {
        GlassIcon("Statistics", symbol: "chart.xyaxis.line") { navigation.showsStatistics = true }
            .foregroundStyle(navigation.showsStatistics ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .help("Statistics")
            .accessibilityAddTraits(navigation.showsStatistics ? .isSelected : [])
            .padding(10)
    }
}

private struct UnreadablePresets: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if !app.unreadablePresets.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label("\(app.unreadablePresets.count) presets cannot be read", systemImage: "exclamationmark.triangle")
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(app.unreadablePresets.map(\.file)) }
                    .controlSize(.small)
            }
            .glassButtons()
            .font(.caption)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(app.unreadablePresets.map { Texts.error($0.error) }.joined(separator: "\n"))
        }
    }
}
