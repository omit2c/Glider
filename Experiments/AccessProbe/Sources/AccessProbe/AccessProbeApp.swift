import AppKit
import Security
import SwiftUI

@main
struct AccessProbeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("Glider Access Probe", id: "main") {
            ProbeView(log: delegate.log)
        }
        .defaultSize(width: 820, height: 640)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let log = ProbeLog()

    func applicationDidFinishLaunching(_: Notification) {
        log.write("Launched. \(signingSummary())")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }

    func applicationWillTerminate(_: Notification) {
        log.write("Quit")
    }

    /// What decides whether permissions survive a rebuild, without the certificate name or team ID.
    private func signingSummary() -> String {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
              == errSecSuccess, let information = information as? [CFString: Any]
        else { return "Build \(build), signature unreadable" }
        let identifier = information[kSecCodeInfoIdentifier] as? String ?? "none"
        let hash = (information[kSecCodeInfoUnique] as? Data)?.prefix(6).map { String(format: "%02x", $0) }.joined()
        let isAdHoc = (information[kSecCodeInfoCertificates] as? [Any] ?? []).isEmpty
        return "Build \(build), signing identifier \(identifier), "
            + "code hash \(hash ?? "none"), \(isAdHoc ? "no certificate" : "signed with a certificate")"
    }
}

struct ProbeView: View {
    let log: ProbeLog
    @State private var running: String?
    @State private var folderPath = ""
    @State private var shareURL = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Each button runs one check. macOS may ask for permission while a check runs.")
            buttons.disabled(running != nil)
            HStack {
                if let running {
                    ProgressView().controlSize(.small)
                    Text("Running: \(running)")
                } else {
                    Text("Ready")
                }
            }
            .frame(height: 18)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(log.window.lines) { Text($0.text).frame(maxWidth: .infinity, alignment: .leading) }
                }
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
            }
            .defaultScrollAnchor(.bottom)
            .background(.background.secondary)
        }
        .padding()
        .frame(minWidth: 700, minHeight: 520)
    }

    private var buttons: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            row("iCloud") {
                check("iCloud Drive") { Checks.iCloudDriveRoot(log: $0) }
                check("iCloud app folders") { await Checks.iCloudAppFolders(log: $0) }
                check("iCloud probe") { await Checks.iCloudProbe(log: $0) }
                check("iCloud backup check") { await Checks.iCloudBackup(log: $0) }
            }
            row("Folders") {
                check("Desktop") { Checks.homeFolder("Desktop", log: $0) }
                check("Documents") { Checks.homeFolder("Documents", log: $0) }
                check("Downloads") { Checks.homeFolder("Downloads", log: $0) }
            }
            row("Network share") {
                TextField("Folder path, such as /Volumes/share", text: $folderPath)
                check("Network folder") { [folderPath] in Checks.typedFolder(folderPath, log: $0) }
            }
            row("Mount SMB") {
                TextField("smb://server/share", text: $shareURL)
                check("Mount SMB") { [shareURL] in await Checks.mountSMB(shareURL, log: $0) }
            }
            row("Folder picker") {
                check("Pick folder") { await Checks.pickedFolder(log: $0) }
                check("Open saved bookmark") { Checks.savedBookmark(log: $0) }
            }
            row("System") {
                check("Wi-Fi name") { await Checks.wifiName(log: $0) }
                check("Full Disk Access") { Checks.fullDiskAccess(log: $0) }
            }
        }
    }

    private func row(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            HStack { content() }
        }
    }

    /// One check at a time, so a permission prompt always belongs to the check that is running.
    private func check(_ name: String, _ body: @escaping @Sendable (@escaping Log) async -> Void) -> some View {
        Button(name) {
            running = name
            let log = log
            log.write("START \(name)")
            Task {
                let duration = await Task.detached {
                    await ContinuousClock().measure { await body { log.write($0) } }
                }.value
                log.write("END \(name), took \(duration.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2))))")
                running = nil
            }
        }
    }
}
