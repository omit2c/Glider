import SwiftUI

/// The app icon. Under the pointer, the orange wing glides back to where the oldest version is and flies forward again,
/// leaving a glass wing behind at each stop, just like every backup leaves an earlier version behind.
struct FlyingIcon: View {
    private static let back = 0.45, forward = 1.05

    @Environment(\.accessibilityReduceMotion) private var isCalm
    @State private var flights = 0
    @State private var landing = Date.distantPast
    let size: CGFloat

    var body: some View {
        Color.clear
            .frame(width: size, height: size)
            .keyframeAnimator(initialValue: 1.0, trigger: flights) { [isCalm, size] frame, time in
                frame.overlay { IconLayers(time: time, isCalm: isCalm, size: size) }
            } keyframes: { _ in
                KeyframeTrack {
                    LinearKeyframe(0, duration: Self.back, timingCurve: .easeInOut)
                    LinearKeyframe(1, duration: Self.forward, timingCurve: .bezier(
                        startControlPoint: UnitPoint(x: 0.4, y: 0), endControlPoint: UnitPoint(x: 0.2, y: 1)))
                }
            }
            .contentShape(.rect(cornerRadius: size * 0.22))
            .onHover { isInside in
                // A flight always ends, even if the pointer leaves or comes back.
                guard isInside, .now >= landing else { return }
                landing = .now + Self.back + Self.forward
                flights += 1
            }
    }
}

/// The layers of `AppIcon.icon`, each rendered by Icon Composer with its glass and its shadow. They have to be rendered
/// again if the icon changes. A beta has the ground and the two older wings of `AppIconBeta.icon`.
private struct IconLayers: View {
    /// Where a wing is in the icon, which is 1024 points wide.
    private struct Pose { let x, y, angle, scale: Double }

    private static let oldest = Pose(x: 503.1, y: 675.8, angle: 0, scale: 3.3)
    private static let earlier = Pose(x: 567.5, y: 529.9, angle: 26, scale: 3.6)
    private static let current = Pose(x: 704.2, y: 429.9, angle: 52, scale: 3.8)

    private static let suffix = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String == "AppIconBeta" ? "Beta" : ""

    /// 0 is the oldest version, 0.5 the one after it, and 1 is now.
    let time: Double
    /// The orange wing stays where it is, and only the glass wings fade.
    let isCalm: Bool
    let size: CGFloat

    var body: some View {
        let pose = isCalm ? Self.current : pose
        let anchor = UnitPoint(x: Self.current.x / 1024, y: Self.current.y / 1024)
        ZStack {
            layer("IconGround" + Self.suffix).shadow(color: .black.opacity(0.3), radius: size * 0.025, y: size * 0.015)
            layer("IconOldest" + Self.suffix).opacity(visibility(since: 0))
            layer("IconEarlier" + Self.suffix).opacity(visibility(since: 0.5))
            layer("IconCurrent")
                .scaleEffect(pose.scale / Self.current.scale, anchor: anchor)
                .rotationEffect(.degrees(pose.angle - Self.current.angle), anchor: anchor)
                .offset(x: (pose.x - Self.current.x) / 1024 * size, y: (pose.y - Self.current.y) / 1024 * size)
        }
        .frame(width: size, height: size)
    }

    private func layer(_ name: String) -> some View { Image(name).resizable().interpolation(.high) }

    /// A glass wing appears while the orange one still covers it.
    private func visibility(since start: Double) -> Double { min(max((time - start) / 0.15, 0), 1) }

    /// On one smooth curve through all three.
    private var pose: Pose {
        func between(_ value: KeyPath<Pose, Double>) -> Double {
            Self.oldest[keyPath: value] * (2 * time - 1) * (time - 1)
                + Self.earlier[keyPath: value] * 4 * time * (1 - time)
                + Self.current[keyPath: value] * time * (2 * time - 1)
        }
        return Pose(x: between(\.x), y: between(\.y), angle: between(\.angle), scale: between(\.scale))
    }
}
