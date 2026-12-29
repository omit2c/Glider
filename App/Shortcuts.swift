import AppIntents
import AppKit
import GliderState

/// What Shortcuts, Siri and Spotlight can do with Glider: start the backup of a preset.
@MainActor enum Shortcuts {
    static func start(_ app: AppModel, _ autopilot: Autopilot) {
        AppDependencyManager.shared.add(dependency: app)
        AppDependencyManager.shared.add(dependency: autopilot)
    }

    /// Siri learns the names of the presets, now and with every change.
    static func follow(_ app: AppModel) {
        withObservationTracking { _ = app.presets.map(\.preset.name) } onChange: { Task { @MainActor in follow(app) } }
        GliderShortcuts.updateAppShortcutParameters()
    }

    /// Then the window stays closed. A person who opens Glider always comes with an event that says so.
    static func haveOpenedGlider(_ launch: Notification) -> Bool {
        let isOrdinary = launch.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        return !isOrdinary && NSAppleEventManager.shared().currentAppleEvent == nil
    }
}

struct PresetEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Preset"
    static let defaultQuery = PresetQuery()

    let id: UUID
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: LocalizedStringResource(stringLiteral: name)) }
}

struct PresetQuery: EntityStringQuery {
    @Dependency private var app: AppModel

    func entities(for identifiers: [UUID]) async throws -> [PresetEntity] { await all().filter { identifiers.contains($0.id) } }

    func entities(matching string: String) async throws -> [PresetEntity] {
        await all().filter { $0.name.localizedStandardContains(string) }
    }

    func suggestedEntities() async throws -> [PresetEntity] { await all() }

    @MainActor private func all() async -> [PresetEntity] {
        await app.loaded()
        return app.presets.map { PresetEntity(id: $0.id, name: $0.preset.name) }
    }
}

struct BackUpIntent: AppIntent {
    static let title: LocalizedStringResource = "Back Up Preset"
    static let description = IntentDescription("Starts the backup of a preset. Glider does not open its window for that.")
    static let openAppWhenRun = false

    static var parameterSummary: some ParameterSummary { Summary("Back up \(\.$preset)") }

    @Parameter(title: "Preset") var preset: PresetEntity
    @Dependency private var autopilot: Autopilot

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let hasStarted = try await autopilot.requestBackup(of: preset.id)
            return .result(dialog: hasStarted ? "The backup of “\(preset.name)” has started." : "“\(preset.name)” is already being backed up.")
        } catch { throw ShortcutError(refusal: error, preset: preset.name) }
    }
}

/// Shortcuts and Siri show or say this to the user.
struct ShortcutError: Error, CustomLocalizedStringResourceConvertible {
    let refusal: Autopilot.Refusal
    let preset: String

    var localizedStringResource: LocalizedStringResource {
        switch refusal {
        case .removed: "Glider has no preset “\(preset)” any more."
        case .noFolders: "“\(preset)” has no folders to back up. Add some in Glider first."
        case .neverBackedUp: "Start the first backup of “\(preset)” in Glider. It shows you a preview before it copies anything."
        case .condition(let condition): LocalizedStringResource(stringLiteral: Texts.condition(condition))
        }
    }
}

struct GliderShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: BackUpIntent(),
            phrases: [
                "Back up \(\.$preset) with \(.applicationName)",
                "Start the backup \(\.$preset) in \(.applicationName)",
                "Start a backup with \(.applicationName)",
            ],
            shortTitle: "Back Up Preset", systemImageName: "externaldrive")
    }
}
