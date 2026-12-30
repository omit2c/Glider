import SwiftUI

/// The page in the settings that says what Glider is, how current it is and where it comes from.
struct AboutPage: View {
    /// What the search finds on this page.
    static var names: [String] {
        var names = [
            String(localized: "About"), String(localized: "Source Code"), String(localized: "Report a Problem"), String(localized: "License"),
            String(localized: "Contact"), String(localized: "Privacy Policy"),
        ]
        #if !APP_STORE
        names += [String(localized: "Updates"), String(localized: "Check for updates automatically")]
        #endif
        return names
    }

    private static let repository = URL(string: "https://github.com/omit2c/Glider")!
    private static let contact = URL(string: "https://timoco.de/imprint/")!

    @Environment(Updates.self) private var updates

    var body: some View {
        Form {
            Section { header }
            #if !APP_STORE
            Section("Updates") { updateRows }
            #endif
            // The App Store requires both in the app.
            Section {
                LinkRow("Contact", symbol: "envelope", detail: "timoco.de", url: Self.contact)
                LinkRow("Privacy Policy", symbol: "hand.raised", detail: "GitHub", url: Self.repository.appending(path: "blob/main/docs/privacy.md"))
            }
            Section {
                LinkRow("Source Code", symbol: "chevron.left.forwardslash.chevron.right", detail: "github.com/omit2c/Glider", url: Self.repository)
                LinkRow("Report a Problem", symbol: "ladybug", detail: "GitHub Issues", url: Self.repository.appending(path: "issues"))
                LinkRow("License", symbol: "doc.text", detail: "MIT", url: Self.repository.appending(path: "blob/main/LICENSE"))
                if let license = Bundle.main.url(forResource: "Sparkle", withExtension: "txt") {
                    LinkRow("Sparkle, which installs the updates", symbol: "shippingbox", detail: "License", url: license)
                }
            } header: {
                Text("Open Source")
            } footer: {
                Text(verbatim: "© 2026 Glider contributors").frame(maxWidth: .infinity).padding(.top, 8)
            }
        }
        .formStyle(.grouped)
        #if !APP_STORE
        .onAppear { updates.refresh() }
        // Sparkle asks in a window of its own whether it may look for updates.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in updates.refresh() }
        #endif
    }

    private var header: some View {
        VStack(spacing: 0) {
            FlyingIcon(size: 90)
                .padding(11)
                .help("The orange wing is the current state of your files. The glass wings behind it are earlier versions.")
                .accessibilityHidden(true)
            Text(verbatim: "Glider")
                .font(.title.bold())
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 6)
            // Can be selected, because a report of a problem needs it.
            Text("Version \(AppVersion.current) (\(AppVersion.build))")
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .textSelection(.enabled)
                .padding(.top, 2)
            Text("Backs up iCloud Drive and other folders, and keeps every file readable in Finder.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 10)
        .padding(.bottom, 14)
    }

    #if !APP_STORE
    @ViewBuilder private var updateRows: some View {
        if !updates.isSupported {
            Text("This copy was built from source, so it does not update itself.").foregroundStyle(.secondary)
        } else {
            if updates.isWaiting {
                LabeledContent {} label: {
                    Text("Ready to Update")
                    Text("Restarts when nothing is running")
                }
            } else if let version = updates.available {
                LabeledContent {
                    Button("Update…") { updates.check() }.prominent()
                } label: {
                    Text("Glider \(version) is available")
                    if let date = updates.lastCheck { Text("Last check: \(Texts.recent(date, inSentence: true))") }
                }
            } else {
                LabeledContent {
                    Button("Check Now") { updates.check() }
                } label: {
                    Text("Last check")
                    Text(updates.lastCheck.map { Texts.recent($0) } ?? String(localized: "Not checked yet"))
                }
            }
            Toggle(isOn: Binding { updates.isAutomatic } set: { updates.setAutomatic($0) }) {
                Text("Check for updates automatically")
                Text("Once a day. Glider sends nothing about your Mac or your files, and asks before it installs anything.")
            }
        }
    }
    #endif
}

/// A row that opens something outside of Glider. All of it can be clicked.
private struct LinkRow: View {
    private let title: LocalizedStringKey
    private let symbol: String
    private let detail: LocalizedStringKey
    private let url: URL
    @State private var isHovered = false

    init(_ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey, url: URL) {
        (self.title, self.symbol, self.detail, self.url) = (title, symbol, detail, url)
    }

    var body: some View {
        Button { NSWorkspace.shared.open(url) } label: {
            HStack(spacing: 8) {
                ItemIcon(symbol: symbol)
                Text(title)
                Spacer()
                HStack(spacing: 4) {
                    Text(detail)
                    Image(systemName: "arrow.up.forward").imageScale(.small).accessibilityHidden(true)
                }
                .foregroundStyle(isHovered ? .primary : .secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(.isLink)
        .accessibilityRemoveTraits(.isButton)
    }
}
