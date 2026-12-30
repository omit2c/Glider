import GliderEngine
import ServiceManagement
import SwiftUI

struct OnboardingWindow: View {
    @Environment(Navigation.self) private var navigation
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var starterSheet: Navigation.Sheet?

    static let width: CGFloat = 1000
    // SwiftUI sizes the content below the title bar, even when the title is hidden.
    static let titleBarHeight = NSWindow.frameRect(forContentRect: .zero, styleMask: [.titled, .closable]).height
    static let contentHeight = 620 - titleBarHeight

    var body: some View {
        Onboarding { sheet in
            starterSheet = sheet
            dismissWindow(id: Navigation.WindowID.onboarding.rawValue)
        } closed: {
            let sheet = starterSheet
            starterSheet = nil
            Task { navigation.finishWelcome(opening: sheet) }
        }
        .id(navigation.welcomeSession)
        .onAppear { navigation.window(.onboarding, isVisible: true) }
        .onDisappear { navigation.window(.onboarding, isVisible: false) }
    }
}

enum OnboardingInk {
    static let orange = Color(red: 1, green: 106 / 255, blue: 61 / 255)
    static let blue = Color(red: 191 / 255, green: 230 / 255, blue: 240 / 255)
    static let secondary = Color(red: 174 / 255, green: 193 / 255, blue: 203 / 255)
    static let surface = Color(red: 17 / 255, green: 34 / 255, blue: 46 / 255)
}

private struct Onboarding: View {
    private enum Page: Int, CaseIterable {
        case welcome, features, permissions, firstBackup
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = Page.welcome
    @State private var direction: CGFloat = 1
    @State private var hasLanded = false
    @State private var isSkipped = false
    let finish: (Navigation.Sheet?) -> Void
    let closed: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                content.id(page).transition(pageTransition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if hasLanded {
                bottomBar.transition(reveal)
            }
        }
        .frame(width: OnboardingWindow.width, height: OnboardingWindow.contentHeight)
        .background {
            ZStack {
                NightSky(showsHorizon: page != .welcome)
                if page == .welcome {
                    WelcomeSky(isSkipped: isSkipped) {
                        guard !hasLanded else { return }
                        withAnimation(.easeOut(duration: reduceMotion ? 0.2 : 0.45)) { hasLanded = true }
                    }
                    .transition(.opacity)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .overlay {
            if !hasLanded {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { isSkipped = true }
                    .accessibilityHidden(true)
                    .ignoresSafeArea()
            }
        }
        .background {
            OnboardingWindowEvents(skip: {
                guard !hasLanded else { return false }
                isSkipped = true
                return true
            }, closed: closed)
        }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .welcome:
            GeometryReader { geometry in
                if hasLanded {
                    introduction(
                        "Your files, in two places.",
                        "Glider copies your folders, iCloud Drive and photos to a drive or server of yours.",
                        alignment: .center
                    )
                    .frame(maxWidth: 580)
                    .position(x: geometry.size.width / 2, y: 409 - OnboardingWindow.titleBarHeight)
                    .transition(reveal)
                }
            }
        case .features:
            split(
                "Backups you can open in Finder",
                "Glider makes normal files and folders, not one big archive. You can read them on any Mac, also without Glider."
            ) { OnboardingTiles() }
        case .permissions:
            split(
                "What Glider may do",
                "All of this is optional. You can change it later in Settings."
            ) { OnboardingPermissions() }
        case .firstBackup:
            split(
                "What should Glider back up first?",
                "You choose the folders and the destination next. Nothing is copied until you have seen a preview."
            ) { firstBackup }
        }
    }

    private func introduction(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, alignment: HorizontalAlignment = .leading) -> some View {
        VStack(alignment: alignment, spacing: 15) {
            Text(title)
                .font(.system(size: 34, weight: .semibold))
                .tracking(-0.65)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(.system(size: 16))
                .lineSpacing(4)
                .foregroundStyle(OnboardingInk.secondary)
        }
        .multilineTextAlignment(alignment == .center ? .center : .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func split(
        _ title: LocalizedStringKey, _ detail: LocalizedStringKey, @ViewBuilder right: () -> some View
    ) -> some View {
        HStack(spacing: 54) {
            introduction(title, detail)
                .frame(width: 320, alignment: .leading)
            right().frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 53)
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            if page != .welcome {
                GlassIcon("Back", symbol: "chevron.left") { move(by: -1) }
                    .keyboardShortcut("[", modifiers: .command)
                    .help("Back")
                    .background(.white.opacity(0.08), in: .circle)
            }
            HStack(spacing: 5) {
                ForEach(Page.allCases, id: \.rawValue) { step in
                    Capsule()
                        .fill(step == page ? OnboardingInk.orange : OnboardingInk.blue.opacity(step.rawValue < page.rawValue ? 0.46 : 0.20))
                        .frame(width: step == page ? 32 : 12, height: 3)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Step \(page.rawValue + 1) of \(Page.allCases.count)"))

            Spacer()

            if page == .firstBackup {
                Button { finish(nil) } label: { Text("Set Up Later").foregroundStyle(.white) }
                    .background(.white.opacity(0.08), in: .capsule)
            } else {
                Button { move(by: 1) } label: {
                    HStack(spacing: 9) {
                        Text(page == .welcome ? "Get Started" : "Continue")
                        Image(systemName: "return")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 20, height: 19)
                            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.25)) }
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                }
                .keyboardShortcut(.defaultAction)
                .prominent(false)
                .background(.white.opacity(0.08), in: .capsule)
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .controlSize(.large)
        .glassButtons()
        .padding(.horizontal, 27)
        .frame(height: 68)
    }

    private var reveal: AnyTransition {
        reduceMotion ? .opacity : .offset(y: 9).combined(with: .opacity)
    }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .offset(x: 22 * direction).combined(with: .opacity),
            removal: .offset(x: -22 * direction).combined(with: .opacity)
        )
    }

    private func move(by offset: Int) {
        guard let next = Page(rawValue: page.rawValue + offset) else { return }
        isSkipped = true
        withAnimation(.easeOut(duration: 0.28)) {
            direction = CGFloat(offset)
            page = next
        }
    }

    private var firstBackup: some View {
        VStack(spacing: 12) {
            BackupChoice("Files and Folders", detail: "iCloud Drive, your documents or any other folder.", sprite: .folder) {
                finish(.newPreset())
            }
            if #available(macOS 27, *) {
                BackupChoice("Photos Library", detail: "Originals and edited versions, also those in iCloud.", sprite: .picture) {
                    finish(.newPreset(startsWithPhotos: true))
                }
            }
            BackupChoice("Connect Existing Backup", detail: "Continue or restore a backup from before.", sprite: .drive) {
                finish(.connect)
            }
        }
    }
}

private struct BackupChoice: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let sprite: DitheredSky.BackupSprite
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey, sprite: DitheredSky.BackupSprite, action: @escaping () -> Void) {
        (self.title, self.detail, self.sprite, self.action) = (title, detail, sprite, action)
    }

    var body: some View {
        let highlighted = hovering || focused
        let shape = RoundedRectangle(cornerRadius: 14)
        Button(action: action) {
            HStack(spacing: 18) {
                if let image = DitheredSky.backupSprite(sprite) {
                    StillDots(image: image, cell: 1)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    Text(detail).font(.system(size: 13)).foregroundStyle(OnboardingInk.secondary)
                }
                Spacer(minLength: 10)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(OnboardingInk.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 20)
            .frame(height: 104)
            .background {
                shape.fill(OnboardingInk.surface)
                    .overlay { shape.fill(OnboardingInk.blue.opacity(highlighted ? 0.07 : 0)) }
            }
            .overlay {
                shape.strokeBorder(OnboardingInk.blue.opacity(focused ? 0.60 : hovering ? 0.32 : 0.15)).allowsHitTesting(false)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
    }
}

private struct OnboardingPermissions: View {
    @Environment(AutomationServices.self) private var services
    @Environment(PhotosAccess.self) private var photos

    var body: some View {
        let login = services.loginItem, notifications = services.notifications
        VStack(alignment: .leading, spacing: 0) {
            row(
                "Open at Login", symbol: "power",
                detail: "Glider waits in the menu bar. It only backs up while it is open."
            ) {
                Toggle("Open at Login", isOn: Binding { login.isOn } set: { login.set($0) })
                    .toggleStyle(.switch)
                    .labelsHidden()
                if login.status == .requiresApproval {
                    Button(action: SMAppService.openSystemSettingsLoginItems) {
                        Text("Open System Settings").foregroundStyle(.white)
                    }
                    .background(.white.opacity(0.08), in: .capsule)
                }
            }
            if login.status == .requiresApproval {
                Text("macOS has turned this off for Glider.")
                    .font(.system(size: 13))
                    .foregroundStyle(OnboardingInk.secondary)
                    .padding(.leading, 50)
                    .padding(.bottom, 12)
            }
            if let failure = login.failure {
                Notice(verbatim: failure, .failure)
                    .font(.system(size: 13))
                    .padding(.leading, 50)
                    .padding(.bottom, 12)
            }

            Divider()
            row(
                "Notifications", symbol: "bell",
                detail: "Tells you when a backup fails or needs a decision."
            ) {
                Permission(status: notifications.status, onDarkBackground: true, ask: notifications.ask, openSettings: Notifications.openSettings)
            }

            if photos.status != .notSupported {
                Divider()
                row("Photos", symbol: "photo.on.rectangle.angled", detail: "Only needed to back up your Photos library.") {
                    Permission(status: photoPermission, onDarkBackground: true) {
                        Task { await photos.ask() }
                    } openSettings: {
                        PhotosAccess.openSettings()
                    }
                }
                if photos.status == .limited {
                    Text("Choose Full Access to back up your Photos library.")
                        .font(.system(size: 13))
                        .foregroundStyle(OnboardingInk.secondary)
                        .padding(.leading, 50)
                        .padding(.bottom, 12)
                }
            }
            Divider()
            Text(Sandbox.isActive ? "You choose the folders when you create a preset." : "macOS asks about folders when you add them.")
                .font(.system(size: 13))
                .foregroundStyle(OnboardingInk.secondary)
                .padding(.top, 16)
        }
        .glassButtons()
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }

    private var photoPermission: PermissionStatus {
        switch photos.status {
        case .notAsked, .notSupported: .open
        case .full: .allowed
        case .denied, .limited: .denied
        }
    }

    private func row<Control: View>(
        _ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey, @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 14) {
            OnboardingSymbol(symbol: symbol)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(OnboardingInk.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 10)
            VStack(alignment: .trailing, spacing: 7, content: control)
                .font(.system(size: 12))
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 16)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    private func refresh() async {
        services.loginItem.refresh()
        photos.refresh()
        await services.notifications.refresh()
    }
}

private struct OnboardingSymbol: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(OnboardingInk.blue)
            .frame(width: 36, height: 36)
            .background(OnboardingInk.blue.opacity(0.09), in: .rect(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(OnboardingInk.blue.opacity(0.12)) }
            .accessibilityHidden(true)
    }
}

/// Observes the native close button and catches the intro keys before they reach a button.
private struct OnboardingWindowEvents: NSViewRepresentable {
    let skip: () -> Bool
    let closed: () -> Void

    func makeNSView(context: Context) -> Observer { Observer() }

    func updateNSView(_ view: Observer, context: Context) {
        view.skip = skip
        view.closed = closed
    }

    final class Observer: NSView {
        var skip: (() -> Bool)?
        var closed: (() -> Void)?
        private var monitor: Any?
        private var skippedKey: UInt16?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard let newWindow else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowClosed), name: NSWindow.willCloseNotification, object: newWindow)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self, event.window === window else { return event }
                return handle(event)
            }
        }

        @objc private func windowClosed(_ notification: Notification) { closed?() }

        private func handle(_ event: NSEvent) -> NSEvent? {
            if skippedKey == event.keyCode {
                if event.type == .keyUp {
                    skippedKey = nil
                    return nil
                }
                if event.isARepeat { return nil }
                skippedKey = nil
            }
            guard event.type == .keyDown,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  let characters = event.charactersIgnoringModifiers,
                  ["\r", "\u{3}", " ", "\u{1b}"].contains(characters),
                  skip?() == true else { return event }
            skippedKey = event.keyCode
            return nil
        }
    }
}
