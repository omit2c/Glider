import AppKit
import SwiftUI

struct WelcomeSky: View {
    private let isSkipped: Bool
    private let landed: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var renderer: DitheredSky?
    @State private var icon: CGImage?
    @State private var visible = false
    @State private var began: TimeInterval?
    @State private var elapsed: TimeInterval = 0
    @State private var skipAt: TimeInterval?
    @State private var finished = false
    @State private var slow = false
    @State private var showReducedIcon = false

    init(isSkipped: Bool, landed: @escaping () -> Void) {
        self.isSkipped = isSkipped
        self.landed = landed
    }

    var body: some View {
        GeometryReader { geometry in
            let origin = geometry.frame(in: .global).origin
            let offset = CGPoint(x: pixel(origin.x) - origin.x, y: pixel(origin.y) - origin.y)
            ZStack {
                NightSky(showsHorizon: false)
                TimelineView(.animation(minimumInterval: slow ? 1 / 15 : nil, paused: !running)) { tick in
                    let time = timeNow
                    Group {
                        if let renderer, let icon {
                            ZStack {
                                if reduceMotion {
                                    sky(renderer, icon, at: DitheredSky.settled, offset: offset, size: geometry.size,
                                        sharpness: showReducedIcon ? 1 : 0)
                                        .task {
                                            await Task.yield()
                                            guard !Task.isCancelled else { return }
                                            withAnimation(.easeOut(duration: 0.22)) { showReducedIcon = true }
                                        }
                                } else if let skipAt {
                                    let age = max(0, time - skipAt)
                                    let progress = min(1, age / 0.23)
                                    let mix = progress * progress * (3 - 2 * progress)
                                    if mix < 1 {
                                        sky(renderer, icon, at: skipAt, offset: offset, size: geometry.size).opacity(1 - mix)
                                    }
                                    if mix > 0 {
                                        sky(renderer, icon, at: DitheredSky.settled + age, offset: offset, size: geometry.size).opacity(mix)
                                    }
                                } else {
                                    sky(renderer, icon, at: time, offset: offset, size: geometry.size)
                                }
                            }
                        }
                    }
                    .onChange(of: tick.date) { _, _ in advance() }
                }
            }
        }
        .background(WindowVisibility(visible: $visible))
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            if renderer == nil {
                renderer = DitheredSky()
                icon = NSApp.applicationIconImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
                if reduceMotion || isSkipped { settle() }
            }
            updateClock()
        }
        .onDisappear { pause() }
        .onChange(of: running) { _, _ in updateClock() }
        .onChange(of: isSkipped) { _, skipped in
            guard skipped else { return }
            if !reduceMotion && skipAt == nil && timeNow < DitheredSky.settled { skipAt = timeNow }
            finish()
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { settle() }
            else { showReducedIcon = false }
        }
    }

    private var running: Bool { visible && scenePhase != .background && !reduceMotion }
    private var timeNow: TimeInterval { elapsed + (began.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0) }

    private func pixel(_ value: CGFloat) -> CGFloat { (value * displayScale).rounded() / displayScale }

    private func sky(_ renderer: DitheredSky, _ icon: CGImage, at time: Double,
                     offset: CGPoint, size: CGSize, sharpness: Double? = nil) -> some View {
        ZStack {
            Canvas { context, size in
                guard let frame = renderer.frame(at: time, size: size, icon: icon) else { return }
                let dots = Image(decorative: frame, scale: 1).interpolation(.none)
                context.draw(dots, in: CGRect(origin: offset, size: CGSize(width: CGFloat(frame.width) * DitheredSky.cell,
                                                                          height: CGFloat(frame.height) * DitheredSky.cell)))
            }
            Image(decorative: icon, scale: 1).resizable().interpolation(.high)
                .frame(width: DitheredSky.iconSize, height: DitheredSky.iconSize)
                .position(x: size.width / 2 + offset.x, y: size.height * DitheredSky.iconHeight + offset.y)
                .opacity(sharpness ?? DitheredSky.sharpness(at: time))
        }
    }

    private func updateClock() {
        if running {
            if began == nil { began = ProcessInfo.processInfo.systemUptime }
        } else { pause() }
    }

    private func pause() {
        guard began != nil else { return }
        elapsed = timeNow
        began = nil
    }

    private func advance() {
        let time = timeNow
        if time >= DitheredSky.landing { finish() }
        if !slow && time >= (skipAt.map { $0 + 0.23 } ?? DitheredSky.settled) { slow = true }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        landed()
    }

    private func settle() {
        elapsed = DitheredSky.settled
        began = nil
        skipAt = nil
        slow = true
        finish()
    }
}

/// An `Image` would blur the edges of the dots, even without interpolation.
struct StillDots: View {
    let image: CGImage
    let cell: CGFloat

    var body: some View {
        Canvas { context, size in
            context.draw(Image(decorative: image, scale: 1).interpolation(.none), in: CGRect(origin: .zero, size: size))
        }
        .frame(width: CGFloat(image.width) * cell, height: CGFloat(image.height) * cell)
        .accessibilityHidden(true)
    }
}

struct NightSky: View {
    let showsHorizon: Bool

    var body: some View {
        EllipticalGradient(colors: [Color(red: 12 / 255, green: 32 / 255, blue: 44 / 255),
                                    Color(red: 5 / 255, green: 12 / 255, blue: 18 / 255)],
                           center: UnitPoint(x: 0.5, y: DitheredSky.iconHeight), endRadiusFraction: 0.56)
            .overlay(alignment: .bottom) {
                if showsHorizon, let horizon = DitheredSky.stillHorizon {
                    StillDots(image: horizon, cell: DitheredSky.cell)
                }
            }
    }
}

private struct WindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {
        view.report = { visible = $0 }
    }

    final class Observer: NSView {
        var report: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            let name = NSWindow.didChangeOcclusionStateNotification
            notifications.removeObserver(self, name: name, object: nil)
            if let window {
                notifications.addObserver(self, selector: #selector(occlusionChanged), name: name, object: window)
            }
            // SwiftUI can attach the view during an update.
            Task { @MainActor [weak self] in self?.reportVisibility() }
        }

        @objc private func occlusionChanged(_ notification: Notification) { reportVisibility() }

        private func reportVisibility() { report?(window?.occlusionState.contains(.visible) == true) }
    }
}
