import GliderEngine
import SwiftUI

/// A sentence about how something went, with the same symbols and colors everywhere.
struct Notice: View {
    enum Kind { case success, info, stopped, warning, failure }

    private let text: Text
    private let kind: Kind

    init(_ text: LocalizedStringKey, _ kind: Kind) { (self.text, self.kind) = (Text(text), kind) }
    init(verbatim text: String, _ kind: Kind) { (self.text, self.kind) = (Text(text), kind) }

    var body: some View {
        Label { text } icon: { Image(systemName: symbol).foregroundStyle(color) }
    }

    private var symbol: String {
        switch kind {
        case .success: "checkmark.circle.fill"
        case .info: "info.circle"
        case .stopped: "stop.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .failure: "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch kind {
        case .success: .green
        case .info, .stopped: .secondary
        case .warning: .orange
        case .failure: .red
        }
    }
}

/// A path whose last part stands out, because that is what people look for.
struct PathText: View {
    let path: RelativePath

    var body: some View {
        Text(styled).lineLimit(1).truncationMode(.middle).help(path.description)
    }

    private var styled: AttributedString {
        let name = Texts.name(path)
        var folder = AttributedString(path.description.dropLast(name.count))
        folder.foregroundColor = .secondary
        return folder + AttributedString(name)
    }
}

/// Symbols differ in width. This keeps the names next to them in one line.
struct ItemIcon: View {
    @Environment(\.backgroundProminence) private var background
    let symbol: String
    var color = Color.secondary

    var body: some View {
        Image(systemName: symbol).foregroundStyle(background == .increased ? .white : color)
            .frame(width: 20).accessibilityHidden(true)
    }
}

/// A small round button that only shows a symbol.
struct GlassIcon: View {
    private let title: LocalizedStringKey
    private let symbol: String
    private let action: () -> Void

    init(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) {
        (self.title, self.symbol, self.action) = (title, symbol, action)
    }

    var body: some View {
        let button = Button(action: action) {
            // The same size for all, although a minus is much flatter than a folder.
            Label(title, systemImage: symbol).labelStyle(.iconOnly).frame(width: 14, height: 14)
        }
        if #available(macOS 26, *) {
            button.buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.small)
        } else {
            button.buttonStyle(.borderless)
        }
    }
}

/// A button that opens a menu. A form draws menus in a style of its own, so this one gets the glass directly.
struct GlassMenu<Items: View>: View {
    private let title: LocalizedStringKey
    private let items: Items

    init(_ title: LocalizedStringKey, @ViewBuilder items: () -> Items) { (self.title, self.items) = (title, items()) }

    var body: some View {
        if #available(macOS 26, *) {
            Menu { items } label: {
                HStack(spacing: 5) {
                    Text(title)
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .contentShape(.capsule)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            Menu(title) { items }
        }
    }
}

/// Takes one thing off a list. VoiceOver says which one.
struct RemoveButton: View {
    let name: String
    let action: () -> Void

    var body: some View {
        GlassIcon("Remove", symbol: "minus", action: action)
            .help("Remove")
            .accessibilityLabel(Text("Remove \(name)"))
    }
}

extension View {
    /// Inside a disclosure group, a form centers every row that is narrower than itself.
    func fillsRow() -> some View { frame(maxWidth: .infinity, alignment: .leading) }

    /// Offers to show an item of a source where it is on this Mac. The whole row reacts, not only its text.
    func showsInFinder(_ path: RelativePath, of preset: Preset) -> some View { showsInFinder(path, of: preset) { EmptyView() } }

    func showsInFinder(_ path: RelativePath, of preset: Preset, @ViewBuilder more: () -> some View) -> some View {
        contentShape(.rect).contextMenu {
            // Photos has no files that anybody could show.
            if preset.photos == nil { Button("Show in Finder") { Finder.show(preset.url(of: path)) } }
            more()
        }
    }

    /// Liquid Glass for all buttons and button-like menus inside, on every macOS that has it. The toolbar brings its own.
    @ViewBuilder func glassButtons() -> some View {
        if #available(macOS 26, *) {
            buttonStyle(.glass).menuStyle(.button).buttonBorderShape(.capsule)
        } else { self }
    }

    /// For the one button that matters most. A button with the default shortcut needs this, too, because macOS only
    /// tints it by itself in the standard style.
    @ViewBuilder func prominent(_ isProminent: Bool = true) -> some View {
        if #available(macOS 26, *) {
            if isProminent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if isProminent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }
}

@MainActor enum Finder {
    /// Something that is gone by now has at least a folder where it was.
    static func show(_ url: URL?) {
        var url = url
        while let missing = url, missing.path != "/", !FileManager.default.fileExists(atPath: missing.path) { url = missing.deletingLastPathComponent() }
        guard let url, url.path != "/" else { return NSSound.beep() }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

extension ToolbarContent {
    /// If the window is too narrow, macOS moves other things into the overflow menu first.
    @ToolbarContentBuilder func staysVisible() -> some ToolbarContent {
        if #available(macOS 26.1, *) { visibilityPriority(.high) } else { self }
    }

    @ToolbarContentBuilder func leavesFirst() -> some ToolbarContent {
        if #available(macOS 26.1, *) { visibilityPriority(.low) } else { self }
    }
}
