import Charts
import GliderEngine
import GliderState
import SwiftUI

/// What the backups tell about the files in them. Every section says what it has found, and the chart below shows it.
struct StatisticsPage: View {
    @Environment(AppModel.self) private var app
    /// Empty for all presets together.
    @State private var scope: Preset.ID?
    @State private var failed: Set<Preset.ID> = []
    @State private var isLoading = true

    private struct Known: Hashable {
        let id: Preset.ID, set: UUID?, isBusy: Bool
    }

    var body: some View {
        let models = app.presets.filter(\.hasBackup), chosen = models.first { $0.id == scope }
        let shown = chosen.map { [$0] } ?? models, parts = shown.compactMap(\.statistics)
        Group {
            if let first = parts.first(where: { !$0.backups.isEmpty }) {
                let statistics = parts.count == 1 ? first : parts.reduce(BackupStatistics(), +)
                Findings(statistics: statistics, models: shown, unavailable: shown.filter { failed.contains($0.id) }).id(scope)
            } else if isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let missing = shown.first(where: { failed.contains($0.id) }) {
                ContentUnavailableView(
                    "Not Available", systemImage: "exclamationmark.triangle",
                    description: Text("Glider cannot read its records of “\(missing.preset.name)”. The overview of the preset says more."))
            } else {
                ContentUnavailableView(
                    "No Statistics Yet", systemImage: "chart.xyaxis.line",
                    description: Text("After the first backup, you see here what your files are like and how they change."))
            }
        }
        .glassButtons()
        .navigationTitle("Statistics")
        .toolbar {
            if models.count > 1 {
                ToolbarItem(placement: .primaryAction) {
                    Picker("Preset", selection: Binding { chosen?.id } set: { scope = $0 }) {
                        Text("All Presets").tag(Preset.ID?.none)
                        Divider()
                        ForEach(models) { Text($0.preset.name).tag(Optional($0.id)) }
                    }
                    .pickerStyle(.menu)
                    .help("Choose which backups the statistics are about")
                }
            }
        }
        .task(id: models.map { Known(id: $0.id, set: $0.preset.backupSetID, isBusy: $0.isBusy) }) { await load(models) }
    }

    private func load(_ models: [PresetModel]) async {
        // A backup that runs changes them all the time. They are read once it is done.
        for model in models where !model.isBusy || model.statistics == nil {
            do {
                try await app.loadStatistics(of: model)
                failed.remove(model.id)
            } catch { failed.insert(model.id) }
            if Task.isCancelled { return }
        }
        isLoading = false
    }
}

private struct Findings: View {
    let statistics: BackupStatistics
    let models: [PresetModel]
    let unavailable: [PresetModel]

    var body: some View {
        Form {
            ForEach(unavailable) { model in
                Section { Notice("The backup of “\(model.preset.name)” is missing here, because Glider cannot read its records.", .warning) }
            }
            SizeSection(statistics: statistics)
            OnlyInBackupSection(total: statistics.onlyInBackup, model: models.count == 1 ? models[0] : nil)
            CalendarSection(backups: statistics.backups)
            RhythmSection(rhythm: statistics.rhythm, isPhotos: models.allSatisfy(\.isPhotos))
            YearsSection(years: statistics.years, oldest: statistics.oldest, preset: preset(of: statistics.oldest))
            KindsSection(kinds: statistics.kinds)
            MostChangedSection(items: statistics.mostChanged, preset: preset)
            RecordsSection(statistics: statistics, preset: preset)
            Section {} footer: {
                Text("All of this comes from the records of your backups on this Mac. Glider sends none of it anywhere.")
                    .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
    }

    private func preset(of item: BackupStatistics.Item?) -> Preset? { models.first { $0.id == item?.owner }?.preset }
}

// MARK: Parts

/// A sentence with what was found. The line below it changes to what is under the pointer, so nothing covers the chart.
private struct Finding<Content: View>: View {
    let title: String
    let detail: String
    var pointed: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title3.weight(.semibold)).lineLimit(2).accessibilityAddTraits(.isHeader)
                // Takes the space of the longer text, so that the chart stays where it is.
                Text(detail).opacity(pointed == nil ? 1 : 0)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .topLeading) { if let pointed { Text(pointed).foregroundStyle(.primary).lineLimit(1) } }
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            content
        }
        .padding(.vertical, 6)
    }
}

extension View {
    /// Tells which value of the horizontal axis is under the pointer.
    fileprivate func pointsAt<Value: Plottable>(_ change: @escaping (Value?) -> Void) -> some View {
        chartOverlay { chart in
            GeometryReader { area in
                Rectangle().fill(.clear).contentShape(.rect).onContinuousHover { phase in
                    guard case .active(let place) = phase, let plot = chart.plotFrame.map({ area[$0] }), plot.contains(place) else { return change(nil) }
                    change(chart.value(atX: place.x - plot.minX))
                }
            }
        }
    }
}

/// Days or hours as small squares. A stronger color means more.
private struct HeatGrid: View {
    struct Place: Hashable { let column: Int, row: Int }

    enum Cell: Hashable {
        /// Not part of the time that is shown.
        case outside
        case empty
        /// Something happened, but it did not work out.
        case outlined
        /// From 1 to `levels`.
        case filled(Int)
    }

    static let levels = 4

    let cells: [[Cell]]
    let rowNames: [String]
    let columnNames: [Int: String]
    /// Empty for squares.
    var rowHeight: CGFloat?
    let point: (Place?) -> Void

    @State private var width: CGFloat = 0
    @State private var pointed: Place?

    private static let left: CGFloat = 34, top: CGFloat = 18

    private func cellSize(in width: CGFloat) -> CGSize {
        let column = max(1, (width - Self.left) / CGFloat(max(cells.count, 1)))
        return CGSize(width: column, height: rowHeight ?? column)
    }

    var body: some View {
        Canvas { context, size in
            let cell = cellSize(in: size.width)
            for (column, name) in columnNames {
                context.draw(label(name), at: CGPoint(x: Self.left + CGFloat(column) * cell.width, y: 0), anchor: .topLeading)
            }
            for (row, name) in rowNames.enumerated() where !name.isEmpty {
                context.draw(label(name), at: CGPoint(x: 0, y: Self.top + (CGFloat(row) + 0.5) * cell.height), anchor: .leading)
            }
            for (column, rows) in cells.enumerated() {
                for (row, kind) in rows.enumerated() where kind != .outside {
                    let area = CGRect(
                        x: Self.left + CGFloat(column) * cell.width, y: Self.top + CGFloat(row) * cell.height, width: cell.width - 2, height: cell.height - 2)
                    Self.draw(kind, in: area, of: context)
                    if pointed == Place(column: column, row: row) {
                        context.stroke(Self.shape(area.insetBy(dx: -0.5, dy: -0.5)), with: .style(.primary), lineWidth: 1.5)
                    }
                }
            }
        }
        .frame(height: Self.top + CGFloat(rowNames.count) * cellSize(in: width).height)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onContinuousHover { phase in
            var new: Place?
            let cell = cellSize(in: width)
            if case .active(let place) = phase, place.x >= Self.left, place.y >= Self.top {
                let found = Place(column: Int((place.x - Self.left) / cell.width), row: Int((place.y - Self.top) / cell.height))
                if cells.indices.contains(found.column), cells[found.column].indices.contains(found.row), cells[found.column][found.row] != .outside {
                    new = found
                }
            }
            guard new != pointed else { return }
            pointed = new
            point(new)
        }
    }

    private func label(_ text: String) -> Text { Text(verbatim: text).font(.caption).foregroundStyle(.secondary) }

    private static func shape(_ area: CGRect) -> Path { Path(roundedRect: area, cornerRadius: min(3, area.width / 4)) }

    private static func draw(_ cell: Cell, in area: CGRect, of context: GraphicsContext) {
        switch cell {
        case .outside: break
        case .empty: context.fill(shape(area), with: .color(Color(.quaternaryLabelColor).opacity(0.6)))
        case .outlined: context.stroke(shape(area.insetBy(dx: 0.75, dy: 0.75)), with: .color(Color(.secondaryLabelColor)), lineWidth: 1.5)
        case .filled(let level): context.fill(shape(area), with: .color(.accentColor.opacity([0.3, 0.5, 0.75, 1][level - 1])))
        }
    }

    /// What the colors mean.
    struct Legend: View {
        var outlined: LocalizedStringKey?

        var body: some View {
            HStack(spacing: 6) {
                if let outlined {
                    sample(.outlined)
                    Text(outlined).padding(.trailing, 10)
                }
                Text("Less")
                HStack(spacing: 2) {
                    sample(.empty)
                    ForEach(1...HeatGrid.levels, id: \.self) { sample(.filled($0)) }
                }
                Text("More")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityHidden(true)
        }

        private func sample(_ cell: Cell) -> some View {
            Canvas { context, size in HeatGrid.draw(cell, in: CGRect(origin: .zero, size: size), of: context) }.frame(width: 10, height: 10)
        }
    }
}

/// A line of a ranking. The longest bar belongs to the first one.
private struct RankedBar: View {
    let share: Double

    var body: some View {
        GeometryReader { area in
            RoundedRectangle(cornerRadius: 3).fill(Color.accentColor).frame(width: max(3, area.size.width * min(share, 1)))
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}

// MARK: Sections

private struct SizeSection: View {
    let statistics: BackupStatistics
    @State private var pointed: BackupStatistics.Size?

    var body: some View {
        let sizes = statistics.sizes
        Section {
            Finding(
                title: String(localized: "\(Texts.bytes(statistics.current.bytes)) in \(Texts.files(statistics.current.files))"), detail: detail,
                pointed: pointed.map { "\(Texts.date($0.date)) · \(Texts.total($0.total))" }
            ) {
                if sizes.count > 1 {
                    Chart {
                        ForEach(sizes, id: \.date) { size in
                            LineMark(x: .value("Date", size.date), y: .value("Size", size.total.bytes))
                                .interpolationMethod(.stepEnd)
                                .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                        }
                        if let pointed {
                            RuleMark(x: .value("Date", pointed.date)).foregroundStyle(Color(.tertiaryLabelColor)).lineStyle(StrokeStyle(lineWidth: 1))
                                .accessibilityHidden(true)
                            PointMark(x: .value("Date", pointed.date), y: .value("Size", pointed.total.bytes)).symbolSize(60)
                                .accessibilityHidden(true)
                        }
                    }
                    // The change is what matters here, so the axis does not start at zero.
                    .chartYScale(domain: .automatic(includesZero: false))
                    .chartXScale(domain: sizes[0].date...sizes[sizes.count - 1].date)
                    .chartYAxis {
                        AxisMarks(values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine().foregroundStyle(Color(.separatorColor))
                            AxisValueLabel { if let bytes = value.as(Int64.self) { Text(bytes.formatted(.byteCount(style: .file, spellsOutZero: false))) } }
                        }
                    }
                    .chartXAxis {
                        AxisMarks {
                            AxisGridLine().foregroundStyle(Color(.separatorColor))
                            AxisValueLabel()
                        }
                    }
                    .pointsAt { (date: Date?) in pointed = date.flatMap { date in sizes.last { $0.date <= date } } }
                    .frame(height: 170)
                }
            }
        }
    }

    private var detail: String {
        guard let first = statistics.sizes.first, statistics.sizes.count > 1 else {
            return String(localized: "The newest state of your files. How it grows shows after the next backups.")
        }
        let change = statistics.current.bytes - first.total.bytes, date = first.date.formatted(date: .long, time: .omitted)
        if change == 0 { return String(localized: "As much as after the first backup on \(date)") }
        return change > 0
            ? String(localized: "\(Texts.bytes(change)) more than after the first backup on \(date)")
            : String(localized: "\(Texts.bytes(-change)) less than after the first backup on \(date)")
    }
}

/// The reason to have a backup at all.
private struct OnlyInBackupSection: View {
    @Environment(Navigation.self) private var navigation
    let total: ChangePlan.Total
    /// Empty for several presets, because there would be no single place to go to.
    let model: PresetModel?

    var body: some View {
        if total.files > 0 {
            Section {
                HStack(spacing: 12) {
                    Finding(
                        title: String(localized: "\(total.files) files exist only in the backup"),
                        detail: String(localized: "They are gone from the folders you back up. Glider still has them, \(Texts.bytes(total.bytes)) in all.")
                    ) { EmptyView() }
                    if let model {
                        Button("Open Restore") {
                            navigation.selection = model.id
                            navigation.tab = .restore
                        }
                    }
                }
            }
        }
    }
}

private struct CalendarSection: View {
    private struct Day {
        var finished = 0, unfinished = 0
        var copied = ChangePlan.Total()
    }

    private let days: [Date: Day]
    private let cells: [[HeatGrid.Cell]]
    private let columnNames: [Int: String]
    private let start: Date
    private let counted: Int
    private let covered: Int
    private let first: Date?
    private let copied: Int64
    private let calendar = Calendar.current
    @State private var pointed: Date?

    private static let weeks = 53

    init(backups: [BackupStatistics.Backup], now: Date = .now) {
        let calendar = Calendar.current, today = calendar.startOfDay(for: now)
        let week = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let start = calendar.date(byAdding: .day, value: -7 * (Self.weeks - 1), to: week)!
        var days: [Date: Day] = [:]
        for backup in backups {
            let date = calendar.startOfDay(for: backup.startedAt)
            if [.complete, .omissions].contains(backup.status) { days[date, default: Day()].finished += 1 } else { days[date, default: Day()].unfinished += 1 }
            days[date]!.copied.files += backup.copied.files
            days[date]!.copied.bytes += backup.copied.bytes
        }
        // The first backup copies everything. Without ranks, all others would look the same next to it.
        let ranked = days.values.filter { $0.finished > 0 }.map(\.copied.bytes).sorted()
        func level(_ bytes: Int64) -> Int {
            guard bytes > 0, ranked.count > 1, let rank = ranked.firstIndex(of: bytes) else { return bytes > 0 ? HeatGrid.levels : 1 }
            return 1 + rank * HeatGrid.levels / ranked.count
        }
        var columnNames: [Int: String] = [:]
        cells = (0..<Self.weeks).map { week in
            (0..<7).map { day in
                let date = calendar.date(byAdding: .day, value: week * 7 + day, to: start)!
                // Not in the last columns, where the name would be cut off.
                if calendar.component(.day, from: date) == 1, week < Self.weeks - 2 { columnNames[week] = date.formatted(.dateTime.month(.abbreviated)) }
                guard date <= today else { return .outside }
                guard let found = days[date] else { return .empty }
                return found.finished > 0 ? .filled(level(found.copied.bytes)) : .outlined
            }
        }
        let first = backups.first.map { calendar.startOfDay(for: $0.startedAt) }
        let age = first.flatMap { calendar.dateComponents([.day], from: $0, to: today).day }.map { $0 + 1 } ?? 0
        let earliest = calendar.date(byAdding: .day, value: -364, to: today)!
        counted = min(365, max(1, age))
        covered = days.count { $0.value.finished > 0 && $0.key >= earliest }
        copied = backups.reduce(0) { $0 + $1.copied.bytes }
        (self.days, self.columnNames, self.start, self.first) = (days, columnNames, start, first)
    }

    var body: some View {
        Section {
            Finding(title: title, detail: detail, pointed: pointed.map(text)) {
                VStack(spacing: 8) {
                    HeatGrid(cells: cells, rowNames: weekdays, columnNames: columnNames) { place in
                        pointed = place.flatMap { calendar.date(byAdding: .day, value: $0.column * 7 + $0.row, to: start) }
                    }
                    .accessibilityElement()
                    .accessibilityLabel(Text("Calendar of the last year"))
                    .accessibilityValue(Text(title))
                    HeatGrid.Legend(outlined: days.values.contains { $0.finished == 0 } ? "Not finished" : nil)
                }
            }
        }
    }

    private var title: String {
        covered == 1 && counted == 1
            ? String(localized: "The first backup was today") : String(localized: "Backed up on \(covered) of \(counted) days")
    }

    /// Every second one, because the squares are smaller than the names.
    private var weekdays: [String] {
        (0..<7).map { $0 % 2 == 0 ? calendar.shortStandaloneWeekdaySymbols[(calendar.firstWeekday - 1 + $0) % 7] : "" }
    }

    private var detail: String {
        let bytes = Texts.bytes(copied)
        if counted == 1 { return String(localized: "Glider has copied \(bytes) so far.") }
        guard counted < 365, let first else { return String(localized: "In the last year. All backups together have copied \(bytes).") }
        return String(localized: "Since \(first.formatted(date: .long, time: .omitted)). All backups together have copied \(bytes).")
    }

    private func text(_ date: Date) -> String {
        let name = date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
        guard let day = days[date] else { return "\(name) · " + String(localized: "No backup") }
        if day.finished == 0 { return "\(name) · " + String(localized: "Not finished") }
        let copied = day.copied.files == 0 ? String(localized: "nothing new") : String(localized: "\(Texts.total(day.copied)) copied")
        return "\(name) · " + String(localized: "\(day.finished) backups") + " · \(copied)"
    }
}

private struct RhythmSection: View {
    /// By weekday from Sunday, then by hour.
    let rhythm: [[Int]]
    let isPhotos: Bool
    @State private var pointed: HeatGrid.Place?

    private var calendar: Calendar { .current }
    /// Fewer days are no habit yet.
    private static let minimum = 5

    var body: some View {
        let most = rhythm.joined().max() ?? 0
        if most >= Self.minimum, let peak {
            let cells = (0..<24).map { hour in
                (0..<7).map { row -> HeatGrid.Cell in
                    let days = rhythm[weekday(row)][hour]
                    return days == 0 ? .empty : .filled((days * HeatGrid.levels + most - 1) / most)
                }
            }
            Section {
                Finding(title: title(peak), detail: String(localized: "On how many days something changed in each hour of the week"), pointed: pointed.map(text)) {
                    VStack(spacing: 8) {
                        HeatGrid(
                            cells: cells, rowNames: (0..<7).map { calendar.shortStandaloneWeekdaySymbols[weekday($0)] },
                            columnNames: Dictionary(uniqueKeysWithValues: stride(from: 0, to: 24, by: 3).map { ($0, time($0)) }), rowHeight: 20
                        ) { pointed = $0 }
                        .accessibilityElement()
                        .accessibilityLabel(Text("Hours of the week"))
                        .accessibilityValue(Text(title(peak)))
                        HeatGrid.Legend()
                    }
                }
            }
        }
    }

    private var peak: (weekday: Int, hour: Int)? {
        let hours = rhythm.enumerated().flatMap { day in day.element.enumerated().map { (day.offset, $0.offset, $0.element) } }
        return hours.max { $0.2 < $1.2 }.map { ($0.0, $0.1) }
    }

    private func weekday(_ row: Int) -> Int { (calendar.firstWeekday - 1 + row) % 7 }

    private func time(_ hour: Int) -> String {
        // Any day without a change of the clocks.
        let date = calendar.date(from: DateComponents(year: 2024, month: 1, day: 10, hour: hour % 24))!
        return date.formatted(date: .omitted, time: .shortened)
    }

    private func title(_ peak: (weekday: Int, hour: Int)) -> String {
        let day = calendar.standaloneWeekdaySymbols[peak.weekday], time = time(peak.hour)
        return isPhotos
            ? String(localized: "You take photos most often on a \(day) after \(time)")
            : String(localized: "Your files change most often on a \(day) after \(time)")
    }

    private func text(_ place: HeatGrid.Place) -> String {
        let day = weekday(place.row)
        return "\(calendar.standaloneWeekdaySymbols[day]), \(time(place.column)) – \(time(place.column + 1)) · "
            + String(localized: "\(rhythm[day][place.column]) days")
    }
}

private struct YearsSection: View {
    let years: [Int: ChangePlan.Total]
    let oldest: BackupStatistics.Item?
    let preset: Preset?
    @State private var pointed: Int?

    var body: some View {
        if let oldest, let first = years.keys.min(), let last = years.keys.max(), first < last {
            // Two years alone would be two huge bars.
            let start = min(first, last - 9), step = (last - start + 10) / 10
            Section {
                Finding(title: String(localized: "Your files go back to \(String(first))"), detail: detail(oldest), pointed: pointed.map(text)) {
                    Chart(start...last, id: \.self) { year in
                        BarMark(x: .value("Year", String(year)), y: .value("Files", years[year]?.files ?? 0), width: .ratio(0.8))
                            .cornerRadius(3)
                            .opacity(pointed == nil || pointed == year ? 1 : 0.4)
                            .accessibilityLabel(String(year))
                            .accessibilityValue(Texts.total(years[year] ?? .init()))
                    }
                    .chartXAxis {
                        // Counted back from the newest year, which always gets a name.
                        AxisMarks { value in
                            if let year = value.as(String.self).flatMap(Int.init), (last - year) % step == 0 { AxisValueLabel() }
                        }
                    }
                    .chartYAxis {
                        AxisMarks(values: .automatic(desiredCount: 3)) {
                            AxisGridLine().foregroundStyle(Color(.separatorColor))
                            AxisValueLabel()
                        }
                    }
                    .pointsAt { (year: String?) in pointed = year.flatMap { Int($0) } }
                    .frame(height: 150)
                }
                .showsInFinder(oldest, of: preset)
            }
        }
    }

    private func detail(_ oldest: BackupStatistics.Item) -> String {
        String(localized: "By the year of their last change. The oldest is “\(Texts.name(oldest.path))” from \(oldest.modifiedAt.formatted(date: .long, time: .omitted)).")
    }

    private func text(_ year: Int) -> String { "\(year) · \(Texts.total(years[year] ?? .init()))" }
}

private struct KindsSection: View {
    let kinds: [FileCategory: ChangePlan.Total]

    var body: some View {
        let ranked = kinds.sorted { ($0.value.bytes, $0.value.files) > ($1.value.bytes, $1.value.files) }
        if ranked.count > 1, let first = ranked.first, first.value.bytes > 0 {
            let all = ranked.reduce(0) { $0 + $1.value.bytes }, share = Double(first.value.bytes) / Double(all)
            Section {
                Finding(
                    title: first.key.finding, detail: String(localized: "\(share.formatted(.percent.precision(.fractionLength(0)))) of \(Texts.bytes(all))")
                ) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                        ForEach(ranked, id: \.key) { kind, total in
                            GridRow {
                                Label { Text(kind.title) } icon: { ItemIcon(symbol: kind.symbol) }.fixedSize()
                                RankedBar(share: Double(total.bytes) / Double(first.value.bytes))
                                Text(Texts.files(total.files)).foregroundStyle(.secondary).gridColumnAlignment(.trailing).fixedSize()
                                Text(Texts.bytes(total.bytes)).gridColumnAlignment(.trailing).fixedSize()
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .monospacedDigit()
                }
            }
        }
    }
}

extension FileCategory {
    fileprivate var title: LocalizedStringKey {
        switch self {
        case .pictures: "Pictures"
        case .videos: "Videos"
        case .audio: "Audio"
        case .documents: "Documents"
        case .code: "Code and data"
        case .archives: "Archives"
        case .other: "Other files"
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .pictures: "photo"
        case .videos: "film"
        case .audio: "waveform"
        case .documents: "doc.text"
        case .code: "curlybraces"
        case .archives: "archivebox"
        case .other: "doc"
        }
    }

    fileprivate var finding: String {
        switch self {
        case .pictures: String(localized: "Pictures take up the most space")
        case .videos: String(localized: "Videos take up the most space")
        case .audio: String(localized: "Audio takes up the most space")
        case .documents: String(localized: "Documents take up the most space")
        case .code: String(localized: "Code and data take up the most space")
        case .archives: String(localized: "Archives take up the most space")
        case .other: String(localized: "Files of other kinds take up the most space")
        }
    }
}

private struct MostChangedSection: View {
    let items: [BackupStatistics.Item]
    let preset: (BackupStatistics.Item?) -> Preset?

    var body: some View {
        if let first = items.first {
            Section {
                Finding(
                    title: String(localized: "Nothing changes as often as “\(Texts.name(first.path))”"),
                    detail: String(localized: "The files with the most versions since the first backup")
                ) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                        ForEach(items) { item in
                            GridRow {
                                HStack(spacing: 8) {
                                    ItemIcon(symbol: "doc")
                                    PathText(path: item.path)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                RankedBar(share: Double(item.versions) / Double(first.versions)).frame(width: 150)
                                Text("\(item.versions) versions").monospacedDigit().gridColumnAlignment(.trailing).fixedSize()
                            }
                            .accessibilityElement(children: .combine)
                            .showsInFinder(item, of: preset(item))
                        }
                    }
                }
            }
        }
    }
}

private struct RecordsSection: View {
    let statistics: BackupStatistics
    let preset: (BackupStatistics.Item?) -> Preset?

    var body: some View {
        if statistics.current.files > 0 {
            Section("Also Found") {
                LabeledContent {
                    Text(statistics.duplicates.files == 0 ? String(localized: "None") : Texts.total(statistics.duplicates)).monospacedDigit()
                } label: {
                    Text("Duplicates")
                    Text("Files with the same contents as another one in the same backup")
                }
                if let item = statistics.largest { row("Largest file", item, value: Texts.bytes(item.bytes)) }
                if let item = statistics.longestName { row("Longest name", item, value: String(localized: "\(item.nameLength) characters")) }
            }
        }
    }

    private func row(_ title: LocalizedStringKey, _ item: BackupStatistics.Item, value: String) -> some View {
        LabeledContent {
            Text(value).monospacedDigit()
        } label: {
            Text(title)
            Text(Texts.name(item.path)).lineLimit(1).truncationMode(.middle).help(item.path.description)
        }
        .showsInFinder(item, of: preset(item))
    }
}

extension View {
    @ViewBuilder fileprivate func showsInFinder(_ item: BackupStatistics.Item, of preset: Preset?) -> some View {
        if let preset { showsInFinder(item.path, of: preset) } else { self }
    }
}
