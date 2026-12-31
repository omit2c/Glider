import GliderEngine
import GliderState
import SwiftUI
import UniformTypeIdentifiers

/// Shows on request what a job does with every single file.
struct ActivitySection: View {
    @AppStorage("showsActivity") private var isShown = false
    let log: ActivityLog
    let preset: Preset

    var body: some View {
        DisclosureGroup(isExpanded: $isShown) {
            ActivityView(log: log, preset: preset).frame(height: 260)
        } label: {
            Label("Activity", systemImage: "apple.terminal")
        }
    }
}

private struct ActivityView: View {
    let log: ActivityLog
    let preset: Preset

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Spacer()
                button("Save Log…", "square.and.arrow.down") { Task { await save() } }
                button("Copy Log", "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                button("Clear Log", "trash") { log.clear() }
            }
            .disabled(log.entries.isEmpty)
            .padding(8)
            ActivityText(log: log, preset: preset, count: log.count, isEmpty: log.entries.isEmpty)
                .overlay {
                    if log.entries.isEmpty { Text("Nothing yet").foregroundStyle(.secondary) }
                }
        }
        .background(.black)
        .clipShape(.rect(cornerRadius: 8))
        // Black in both appearances, like a terminal.
        .environment(\.colorScheme, .dark)
    }

    private func button(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        GlassIcon(title, symbol: symbol, action: action).help(title)
    }

    private var text: String { log.entries.map { ActivityLine($0, of: preset).text + "\n" }.joined() }

    private func save() async {
        let text = text
        let name = String(localized: "Glider Log \(Date.now.formatted(.iso8601.year().month().day()))")
        guard let file = await Panels.newFile(named: name, type: .plainText) else { return }
        do { try Data(text.utf8).write(to: file, options: .atomic) } catch { NSAlert(error: error).runModal() }
    }
}

/// Time, a short word for the kind of step, and what happens to which file.
private struct ActivityLine {
    let time: String
    let tag: String
    let message: String
    let color: NSColor

    init(_ entry: Activity, of preset: Preset) {
        time = entry.time.formatted(.verbatim(
            "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            timeZone: .current, calendar: .current))
        (tag, message, color) = Texts.activity(entry, of: preset)
    }

    var text: String { "\(time) [\(tag)] \(message)" }
}

/// SwiftUI would build a view for each line and cannot select across them. A text view takes thousands of lines and
/// only gets the new ones.
private struct ActivityText: NSViewRepresentable {
    let log: ActivityLog
    let preset: Preset
    // Make SwiftUI call `updateNSView` when something is new or the log was cleared.
    let count: Int
    let isEmpty: Bool

    @MainActor final class Coordinator {
        var log: ActivityLog?
        var shown = 0
        /// Of each line, to take the oldest ones off again.
        var lengths: [Int] = []
    }

    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        // Long lines go on below their text and not below the time.
        style.headIndent = ("00:00:00 " as NSString).size(withAttributes: [.font: font]).width
        return style
    }()

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView(), view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isRichText = true
        view.usesFindBar = true
        view.textContainerInset = NSSize(width: 8, height: 4)
        view.setAccessibilityLabel(String(localized: "Activity"))
        for part in [scroll, view] { part.appearance = NSAppearance(named: .darkAqua) }
        // The other style would put a grey strip next to the text.
        scroll.scrollerStyle = .overlay
        scroll.backgroundColor = .black
        view.backgroundColor = .black
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! NSTextView, state = context.coordinator
        guard let storage = view.textStorage else { return }
        if state.log !== log || isEmpty {
            storage.setAttributedString(NSAttributedString())
            (state.log, state.shown, state.lengths) = (log, isEmpty ? count : 0, [])
        }
        let new = log.entries(since: state.shown)
        state.shown = count
        guard !new.isEmpty else { return }
        // Stays where the user has scrolled to.
        let isAtEnd = scroll.contentView.bounds.maxY >= view.frame.height - 20

        let text = NSMutableAttributedString()
        for entry in new {
            let line = ActivityLine(entry, of: preset), before = text.length
            func add(_ part: String, _ color: NSColor) {
                text.append(NSAttributedString(
                    string: part, attributes: [.font: Self.font, .foregroundColor: color, .paragraphStyle: Self.paragraph]))
            }
            add(line.time + " ", .secondaryLabelColor)
            add("[\(line.tag)] ", line.color)
            add(line.message + "\n", .labelColor)
            state.lengths.append(text.length - before)
        }
        storage.beginEditing()
        storage.append(text)
        let extra = state.lengths.count - ActivityLog.limit
        if extra > 0 {
            storage.deleteCharacters(in: NSRange(location: 0, length: state.lengths.prefix(extra).reduce(0, +)))
            state.lengths.removeFirst(extra)
        }
        storage.endEditing()
        if isAtEnd { view.scrollToEndOfDocument(nil) }
    }
}
