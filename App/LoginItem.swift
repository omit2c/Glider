import AppKit
import ServiceManagement

/// Whether macOS opens Glider at login. The user can change that in System Settings, too.
@MainActor @Observable final class LoginItem {
    private(set) var status = SMAppService.mainApp.status
    private(set) var failure: String?

    var isOn: Bool { status == .enabled || status == .requiresApproval }

    func refresh() { status = SMAppService.mainApp.status }

    func set(_ isOn: Bool) {
        failure = nil
        do {
            if isOn { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { failure = error.localizedDescription }
        refresh()
    }

    /// Then the window stays closed.
    static var hasOpenedGlider: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == kAEOpenApplication
            && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
