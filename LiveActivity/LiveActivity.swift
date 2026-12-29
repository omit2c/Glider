import SwiftUI
import WidgetKit

@main struct LiveActivityBundle: WidgetBundle {
    var body: some Widget { JobActivity() }
}

struct JobActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: JobAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(context.attributes.name, systemImage: symbol).font(.headline)
                    Spacer()
                    Percent(value: context.state.percent)
                }
                Details(state: context.state)
            }
            .padding()
            .tint(Color("AccentColor"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Label(context.attributes.name, systemImage: symbol).font(.headline) }
                DynamicIslandExpandedRegion(.trailing) { Percent(value: context.state.percent) }
                DynamicIslandExpandedRegion(.bottom) { Details(state: context.state).tint(Color("AccentColor")) }
            } compactLeading: {
                Image(systemName: symbol).accessibilityLabel(Text(verbatim: "\(context.attributes.name), \(context.state.phase)"))
            } compactTrailing: {
                Percent(value: context.state.percent)
            } minimal: {
                Image(systemName: symbol).accessibilityLabel(Text(verbatim: "\(context.attributes.name), \(context.state.phase)"))
            }
            .keylineTint(Color("AccentColor"))
        }
    }
}

/// The same as in the menu bar item.
private let symbol = "arrow.triangle.2.circlepath"

private struct Percent: View {
    let value: Int?

    var body: some View {
        if let value { Text(value, format: .percent).monospacedDigit() }
    }
}

private struct Details: View {
    let state: JobAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let percent = state.percent { ProgressView(value: Double(percent), total: 100).labelsHidden() }
            HStack {
                Text(state.phase)
                Spacer()
                if let timeLeft = state.timeLeft { Text(timeLeft) }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }
}
