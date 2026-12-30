import GliderState
import SwiftUI

struct MenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow
    let app: AppModel
    let navigation: Navigation

    var body: some View {
        let state = MenuBarState(app)
        Image(systemName: state.symbol).accessibilityLabel(Text("Glider, \(Text(state.text))"))
            .onAppear { navigation.openWindow = { openWindow(id: $0.rawValue) } }
    }
}

/// The one thing about all presets that matters most right now.
@MainActor enum MenuBarState {
    case working, attention, idle

    init(_ app: AppModel) {
        if app.isWorking { self = .working } else if app.presets.contains(where: { [.failed, .needsAttention].contains($0.status) }) {
            self = .attention
        } else { self = .idle }
    }

    var symbol: String {
        switch self {
        case .working: "arrow.triangle.2.circlepath"
        case .attention: "exclamationmark.triangle"
        case .idle: "externaldrive"
        }
    }

    var text: LocalizedStringKey {
        switch self {
        case .working: "backup in progress"
        case .attention: "needs attention"
        case .idle: "nothing to do"
        }
    }
}

struct MenuBarMenu: View {
    let app: AppModel
    let navigation: Navigation
    let updates: Updates

    var body: some View {
        ForEach(app.presets) { model in
            Section(model.preset.name) {
                Text(Texts.summary(of: model))
                if !model.isBusy {
                    if let waiting = model.waiting { Text("Next backup: \(Texts.waiting(waiting))") } else if let next = model.nextStart {
                        Text("Next backup: \(Texts.recent(next, inSentence: true))")
                    }
                }
                if let job = model.job {
                    if job.isPaused {
                        Button("Resume") { job.resume() }
                    } else if job.canPause {
                        Button("Pause") { job.pause() }
                    }
                    Button("Stop") { app.stop(model) }.disabled(job.isStopping)
                } else if model.isQueued {
                    Button("Stop") { app.stop(model) }
                } else {
                    if [.failed, .needsAttention].contains(model.status) {
                        Button("Show Details…") {
                            navigation.selection = model.id
                            navigation.tab = .overview
                            navigation.showWindow()
                        }
                    }
                    Button("Back Up Now") { navigation.backUp(model, in: app) }
                    .disabled(model.preset.sources.isEmpty)
                }
            }
        }
        if app.presets.isEmpty { Text("No presets yet") }
        Divider()
        if updates.isWaiting {
            Text("Updates when nothing is running")
        } else if let version = updates.available {
            Button("Update to Glider \(version)…") { updates.check() }
        }
        Button("Open Glider") { navigation.showEntryWindow(for: app) }
        Button("Settings…") { navigation.showSettings() }
        Divider()
        Button("Quit Glider") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
