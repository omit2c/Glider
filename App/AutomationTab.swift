import GliderEngine
import GliderState
import SwiftUI

struct AutomationTab: View {
    @Environment(AppModel.self) private var app
    @Environment(AutomationServices.self) private var services
    let model: PresetModel

    private enum Rhythm: Hashable { case never, interval, times }

    private var automation: Automation { model.preset.automation ?? Automation() }

    var body: some View {
        Form {
            if automation.hasTrigger { Section { NextBackup(model: model) } }
            schedule
            triggers
            conditions
            SpeedSection(model: model)
        }
        .formStyle(.grouped)
        .onAppear { services.loginItem.refresh() }
    }

    private func change(_ body: (inout Automation) -> Void) {
        var new = automation
        body(&new)
        if new.hasTrigger, !automation.hasTrigger { services.notifications.ask() }
        app.setAutomation(new, of: model)
    }

    private func binding<Value>(_ path: WritableKeyPath<Automation, Value>) -> Binding<Value> {
        Binding { automation[keyPath: path] } set: { value in change { $0[keyPath: path] = value } }
    }

    // MARK: Schedule

    private var rhythm: Binding<Rhythm> {
        Binding {
            switch automation.schedule {
            case nil: .never
            case .every: .interval
            case .at: .times
            }
        } set: { rhythm in
            change {
                $0.schedule = switch rhythm {
                case .never: nil
                case .interval: .every(minutes: 60)
                case .times: .at(minutes: [20 * 60], weekdays: Set(1...7))
                }
            }
        }
    }

    private var schedule: some View {
        Section("Schedule") {
            Picker("Back up", selection: rhythm) {
                Text("Only when I start it").tag(Rhythm.never)
                Text("At regular intervals").tag(Rhythm.interval)
                Text("At fixed times").tag(Rhythm.times)
            }
            switch automation.schedule {
            case .every(let minutes):
                Picker("Every", selection: Binding { minutes } set: { new in change { $0.schedule = .every(minutes: new) } }) {
                    ForEach([15, 30, 60, 120, 240, 360, 720, 1440].contains(minutes) ? [15, 30, 60, 120, 240, 360, 720, 1440] : [minutes], id: \.self) {
                        Text(Texts.duration(.seconds($0 * 60))).tag($0)
                    }
                }
            case .at(let minutes, let weekdays):
                TimesEditor(minutes: minutes, weekdays: weekdays) { new in change { $0.schedule = new } }
                Toggle(isOn: binding(\.catchesUp)) {
                    Text("Make up for a missed backup")
                    Text("If the Mac was asleep or Glider was not open at that time.")
                }
            case nil: EmptyView()
            }
        }
    }

    private var triggers: some View {
        Section {
            Toggle("After Glider is opened", isOn: binding(\.startsAtLaunch))
            Toggle("When the destination is connected", isOn: binding(\.startsOnConnect))
        } header: {
            Text("Also Back Up")
        } footer: {
            if automation.hasTrigger, !services.loginItem.isOn {
                HStack {
                    Text("Glider only backs up while it is open. The menu bar item is enough.")
                    Spacer()
                    Button("Open at Login") { services.loginItem.set(true) }
                }
            }
        }
    }

    // MARK: Conditions

    private var conditions: some View {
        Section {
            Toggle("Only with mains power", isOn: binding(\.needsMainsPower))
            WiFiCondition(names: binding(\.wifiNetworks), allowsWired: binding(\.allowsWired))
            Toggle("Only with enough space at the destination", isOn: Binding { automation.minimumFreeSpace != nil } set: { isOn in
                change { $0.minimumFreeSpace = isOn ? 50_000_000_000 : nil }
            })
            if let bytes = automation.minimumFreeSpace {
                LabeledContent("At least") {
                    HStack {
                        TextField("At least", value: Binding { Double(bytes) / 1e9 } set: { value in
                            change { $0.minimumFreeSpace = Int64(max(0, min(value, 1e6)) * 1e9) }
                        }, format: .number)
                            .labelsHidden().frame(width: 80).multilineTextAlignment(.trailing)
                        Text("GB")
                    }
                }
            }
        } header: {
            Text("Conditions")
        } footer: {
            Text("A backup that is due waits until all conditions are met. A running backup goes on if that changes.")
        }
    }
}

/// Also applies to a backup that is running.
private struct SpeedSection: View {
    @Environment(AppModel.self) private var app
    let model: PresetModel

    private var limit: SpeedLimit? { model.preset.speedLimit }

    private func change(_ body: (inout SpeedLimit?) -> Void) { app.change(model) { body(&$0.speedLimit) } }

    var body: some View {
        Section {
            Toggle(isOn: Binding { limit != nil } set: { isOn in change { $0 = isOn ? SpeedLimit(bytesPerSecond: 10_000_000) : nil } }) {
                Text("Limit the speed")
                Text("So that a backup leaves room for everything else in your network.")
            }
            if let limit {
                LabeledContent("At most") {
                    HStack {
                        TextField("At most", value: Binding { Double(limit.bytesPerSecond) / 1e6 } set: { value in
                            change { $0?.bytesPerSecond = Int64(max(0.1, min(value, 10_000)) * 1e6) }
                        }, format: .number)
                            .labelsHidden().frame(width: 80).multilineTextAlignment(.trailing)
                        Text("MB per second")
                    }
                }
                Toggle("Only at certain times", isOn: Binding { limit.hours != nil } set: { isOn in
                    change { $0?.hours = isOn ? .init(start: 8 * 60, end: 18 * 60) : nil }
                })
                if let hours = limit.hours {
                    DatePicker("From", selection: Binding { ClockTime.date(hours.start) } set: { date in
                        change { $0?.hours?.start = ClockTime.minute(date) }
                    }, displayedComponents: .hourAndMinute)
                    DatePicker("Until", selection: Binding { ClockTime.date(hours.end) } set: { date in
                        change { $0?.hours?.end = ClockTime.minute(date) }
                    }, displayedComponents: .hourAndMinute)
                }
            }
        } header: {
            Text("Speed")
        } footer: {
            if limit != nil {
                Text("Applies to backups and checks of this preset, also while one is running. macOS itself downloads files that are only online, so there is no limit for that. Restoring always runs at full speed.")
            }
        }
    }
}

/// Minutes after midnight, for a picker.
private enum ClockTime {
    static func date(_ minute: Int) -> Date {
        // Not today, which may have a gap in spring.
        Calendar.current.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: minute / 60, minute: minute % 60)) ?? .now
    }

    static func minute(_ date: Date) -> Int {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
}

/// When the next backup starts, or why it does not.
struct NextBackup: View {
    @Environment(AppModel.self) private var app
    @Environment(AutomationServices.self) private var services
    let model: PresetModel
    @State private var isConnecting = false

    var body: some View {
        LabeledContent("Next backup") {
            if !model.hasBackup {
                Text("After you have started the first one yourself").multilineTextAlignment(.trailing)
            } else if model.isBusy {
                Text("Now")
            } else if let waiting = model.waiting {
                VStack(alignment: .trailing, spacing: 6) {
                    Text(Texts.waiting(waiting)).multilineTextAlignment(.trailing)
                    switch waiting {
                    case .login:
                        Button("Log In…") {
                            isConnecting = true
                            Task {
                                do { try await services.autopilot.connect(model) } catch { app.problem = error }
                                isConnecting = false
                            }
                        }
                        .disabled(isConnecting)
                    case .wifiPermission: Button("Allow…") { services.askForWiFiNames() }
                    default: EmptyView()
                    }
                }
            } else if let next = model.nextStart {
                Text(Texts.recent(next))
            } else {
                Text(model.preset.automation?.startsOnConnect == true ? "When the destination is connected" : "When Glider is opened")
            }
        }
    }
}

private struct TimesEditor: View {
    @Environment(\.appearsActive) private var isActive
    let minutes: [Int]
    let weekdays: Set<Int>
    let change: (Schedule) -> Void

    var body: some View {
        ForEach(Array(minutes.enumerated()), id: \.offset) { index, minute in
            HStack {
                DatePicker(index == 0 ? "At" : "And at", selection: Binding { date(minute) } set: { set(index, to: $0) }, displayedComponents: .hourAndMinute)
                if minutes.count > 1 {
                    RemoveButton(name: date(minute).formatted(date: .omitted, time: .shortened)) {
                        var new = minutes
                        new.remove(at: index)
                        change(.at(minutes: new, weekdays: weekdays))
                    }
                }
            }
        }
        Button("Add Time") {
            let free = (minutes.last ?? 0) + 4 * 60
            change(.at(minutes: minutes + [free % (24 * 60)], weekdays: weekdays))
        }
        .disabled(minutes.count >= 12)
        LabeledContent("On") {
            HStack(spacing: 4) {
                ForEach(days, id: \.self) { day in
                    Toggle(Calendar.current.shortStandaloneWeekdaySymbols[day - 1], isOn: Binding { weekdays.contains(day) } set: { isOn in
                        let new = isOn ? weekdays.union([day]) : weekdays.subtracting([day])
                        // A schedule without any day is turned off above.
                        if !new.isEmpty { change(.at(minutes: minutes, weekdays: new)) }
                    })
                    .toggleStyle(.button)
                    // In an inactive window, the background has no accent color.
                    .foregroundStyle(weekdays.contains(day) && isActive ? .white : .primary)
                    .accessibilityLabel(Calendar.current.standaloneWeekdaySymbols[day - 1])
                }
            }
        }
    }

    /// Starts with the first day of the week where the user lives.
    private var days: [Int] { (0..<7).map { (Calendar.current.firstWeekday - 1 + $0) % 7 + 1 } }

    private func date(_ minute: Int) -> Date { ClockTime.date(minute) }

    private func set(_ index: Int, to date: Date) {
        var new = minutes
        new[index] = ClockTime.minute(date)
        change(.at(minutes: new, weekdays: weekdays))
    }
}

private struct WiFiCondition: View {
    @Environment(AutomationServices.self) private var services
    @Binding var names: [String]
    @Binding var allowsWired: Bool
    @State private var isOn = false
    @State private var text = ""
    @State private var current: String?

    var body: some View {
        Toggle("Only in certain Wi-Fi networks", isOn: Binding { isOn || !names.isEmpty } set: { value in
            isOn = value
            if value { services.askForWiFiNames() } else { names = [] }
        })
        .task(id: isOn) { current = await SystemMonitor.wifiName() }
        if isOn || !names.isEmpty {
            ForEach(names, id: \.self) { name in
                HStack {
                    Label(name, systemImage: "wifi")
                    Spacer()
                    RemoveButton(name: name) { names.removeAll { $0 == name } }
                }
            }
            HStack {
                TextField("Network", text: $text, prompt: Text("Name of the network")).labelsHidden().onSubmit { add(text) }
                if let current, !names.contains(current) { Button("Add “\(current)”") { add(current) } }
                Button("Add") { add(text) }.disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Toggle("Also with a network cable", isOn: $allowsWired)
            if names.isEmpty { Text("Without a name here, every network is allowed.").foregroundStyle(.secondary) }
            Text("macOS only tells the name of the network to apps that may use your location. Glider uses it for nothing else.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func add(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !names.contains(name) else { return }
        names.append(name)
        text = ""
    }
}

/// What the views need besides the presets.
@MainActor @Observable final class AutomationServices {
    let autopilot: Autopilot
    let monitor: SystemMonitor
    let notifications: Notifications
    let loginItem = LoginItem()

    init(_ autopilot: Autopilot, _ monitor: SystemMonitor, _ notifications: Notifications) {
        (self.autopilot, self.monitor, self.notifications) = (autopilot, monitor, notifications)
    }

    /// macOS asks only once. After that, System Settings is the only place.
    func askForWiFiNames() {
        if monitor.mayAskForLocation { return monitor.askForLocation() }
        Task {
            guard await !monitor.state().mayReadWiFiName else { return }
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
        }
    }
}
