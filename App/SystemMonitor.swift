import AppKit
import CoreLocation
import CoreWLAN
import GliderState
import IOKit.ps
import Network

/// Tells the autopilot what changes on this Mac.
@MainActor @Observable final class SystemMonitor: NSObject, CLLocationManagerDelegate {
    private(set) var locationStatus = PermissionStatus.open
    private let paths = NWPathMonitor()
    private let location = CLLocationManager()
    @ObservationIgnored private var path: NWPath?
    @ObservationIgnored private var handle: ((SystemEvent) -> Void)?
    @ObservationIgnored private var settling: Task<Void, Never>?

    func start(_ handle: @escaping (SystemEvent) -> Void) {
        self.handle = handle
        location.delegate = self
        paths.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                let isFirst = self?.path == nil
                self?.path = path
                if !isFirst { self?.settle(.networkChanged) }
            }
        }
        paths.start(queue: .main)
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.didWakeNotification) { $0.settle(.woke) }
        observe(workspace, NSWorkspace.didMountNotification) { $0.settle(.volumesChanged) }
        observe(workspace, NSWorkspace.didUnmountNotification) { $0.settle(.volumesChanged) }
        observe(.default, .NSSystemClockDidChange) { $0.handle?(.clockChanged) }
        observe(.default, .NSSystemTimeZoneDidChange) { $0.handle?(.clockChanged) }
        let this = Unmanaged.passUnretained(self).toOpaque()
        // Lives as long as the app, like this object.
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            let monitor = Unmanaged<SystemMonitor>.fromOpaque(context!).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.handle?(.powerChanged) }
        }, this)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping @MainActor (SystemMonitor) -> Void) {
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { body(self) } }
        }
    }

    /// Waking up and changing networks come with several messages, and servers can be found only a little later.
    private func settle(_ event: SystemEvent) {
        settling?.cancel()
        settling = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { handle?(event) }
        }
    }

    func state() async -> SystemState {
        var state = SystemState()
        state.hasMainsPower = Self.hasMainsPower
        state.isOnline = path.map { $0.status == .satisfied } ?? true
        state.isWired = path?.status == .satisfied && path?.availableInterfaces.contains { $0.type == .wiredEthernet } == true
        state.wifiName = await Self.wifiName()
        state.mayReadWiFiName = [.authorizedAlways, .authorized].contains(location.authorizationStatus)
        return state
    }

    /// A Mac without a battery always has it.
    private static var hasMainsPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return true }
        return type != kIOPSBatteryPowerValue
    }

    /// Asks another process, so it stays off the main thread.
    nonisolated static func wifiName() async -> String? {
        await Task.detached { CWWiFiClient.shared().interface()?.ssid() }.value
    }

    // MARK: Permission for the name of the Wi-Fi network

    var mayAskForLocation: Bool { location.authorizationStatus == .notDetermined }

    /// Only called once somebody chooses Wi-Fi networks for a preset.
    func askForLocation() { location.requestWhenInUseAuthorization() }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            locationStatus = switch location.authorizationStatus {
            case .notDetermined: .open
            case .authorizedAlways, .authorized: .allowed
            default: .denied
            }
            handle?(.networkChanged)
        }
    }
}
