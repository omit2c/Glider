import SwiftUI
import WidgetKit

@main struct LiveActivityBundle: WidgetBundle {
    var body: some Widget { JobActivity() }
}

struct JobActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: JobAttributes.self) { context in
            VStack(spacing: 10) {
                HStack {
                    Title(name: context.attributes.name, state: context.state)
                    Spacer(minLength: 12)
                    Percent(state: context.state)
                }
                Progress(state: context.state)
            }
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading, priority: 1) { Title(name: context.attributes.name, state: context.state) }
                DynamicIslandExpandedRegion(.trailing) { Percent(state: context.state) }
                DynamicIslandExpandedRegion(.bottom) { Progress(state: context.state) }
            } compactLeading: {
                Wing(height: 15).accessibilityLabel(context.summary)
            } compactTrailing: {
                CompactPercent(state: context.state)
            } minimal: {
                Minimal(state: context.state).accessibilityLabel(context.summary)
            }
            .keylineTint(.accent)
        }
    }
}

extension ActivityViewContext<JobAttributes> {
    fileprivate var summary: Text { Text(verbatim: "\(attributes.name), \(state.phase)") }
}

extension ShapeStyle where Self == Color {
    fileprivate static var accent: Color { Color("AccentColor") }
}

/// The wing from the icon of the app. The arrows of the menu bar item would look like a second one of it.
private struct Wing: View {
    let height: Double

    var body: some View { Image("Wing").resizable().scaledToFit().frame(height: height).foregroundStyle(.accent) }
}

/// Which backup it is and what happens right now.
private struct Title: View {
    let name: String
    let state: JobAttributes.ContentState

    var body: some View {
        HStack(spacing: 10) {
            Wing(height: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.headline)
                HStack(spacing: 4) {
                    if let hold = state.hold { Image(systemName: hold).imageScale(.small).accessibilityHidden(true) }
                    Text(state.phase)
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct Percent: View {
    let state: JobAttributes.ContentState

    var body: some View {
        if let percent = state.percent {
            Text(percent, format: .percent)
                .font(.system(.title, design: .rounded, weight: .semibold)).monospacedDigit()
                .contentTransition(.numericText(value: Double(percent)))
                .foregroundStyle(state.hold == nil ? .primary : .secondary)
        }
    }
}

private struct Progress: View {
    let state: JobAttributes.ContentState

    var body: some View {
        if let percent = state.percent {
            VStack(alignment: .leading, spacing: 8) {
                Bar(share: Double(percent) / 100, color: state.hold == nil ? .accent : .secondary)
                if let timeLeft = state.timeLeft { Text(timeLeft).font(.subheadline).foregroundStyle(.secondary) }
            }
        }
    }
}

/// The bar and the ring of macOS lose their color in a window that is not active. Here, grey means that nothing moves.
private struct Bar: View {
    let share: Double
    let color: Color

    var body: some View {
        GeometryReader { area in
            Capsule().fill(color).frame(width: max(area.size.height, area.size.width * share))
        }
        .frame(height: 6)
        .background(.quaternary, in: .capsule)
        .accessibilityHidden(true)   // the number is next to it
    }
}

private struct Ring: View {
    let share: Double

    var body: some View {
        Circle().stroke(.quaternary, lineWidth: 3)
            .overlay { Circle().trim(to: share).stroke(.accent, style: .init(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90)) }
            .frame(width: 14, height: 14)
    }
}

/// While nothing moves, the reason says more than a number that stands still.
private struct CompactPercent: View {
    let state: JobAttributes.ContentState

    var body: some View {
        if let hold = state.hold {
            Image(systemName: hold).foregroundStyle(.secondary).accessibilityLabel(state.phase)
        } else if let percent = state.percent {
            Text(percent, format: .percent).monospacedDigit().contentTransition(.numericText(value: Double(percent)))
        }
    }
}

private struct Minimal: View {
    let state: JobAttributes.ContentState

    var body: some View {
        if let hold = state.hold {
            Image(systemName: hold).foregroundStyle(.secondary)
        } else if let percent = state.percent {
            Ring(share: Double(percent) / 100)
        } else {
            Wing(height: 15)
        }
    }
}
