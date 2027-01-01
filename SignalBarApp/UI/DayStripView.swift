import SignalBarCore
import SwiftUI

/// Calendar days as cells of one height, oldest first: red is the share of
/// the day a domain was down, paler means little of the day was watched, and
/// a day without a single check is only a short line.
struct DayStrip: View {
    let cells: [Cell]
    /// The whole strip in words; a drawing's separate value never reaches VoiceOver.
    let summary: String
    /// The cells add up several domains, so their hours are more than a day has.
    var isTotal = false
    var onSelect: ((Date) -> Void)?

    @State private var hovered: Int?

    /// One day, or several where there is less room.
    struct Cell: Equatable {
        var start: Date
        /// The last day in it, the same as `start` for a single one.
        var lastDay: Date
        var upSecs = 0
        var downSecs = 0
        /// How long the days are, today only until now.
        var lengthSecs = 0

        var watchedSecs: Int { upSecs + downSecs }
    }

    var body: some View {
        GeometryReader { proxy in
            let available = proxy.size.width
            let shown = Self.merged(cells, by: Self.mergeFactor(width: available, days: cells.count))
            let step = available / CGFloat(max(shown.count, 1))
            Canvas { context, size in
                let shapes = Self.shapes(shown, step: step, height: size.height, hovered: hovered)
                context.fill(shapes.empty, with: .color(Theme.line))
                context.fill(shapes.pale, with: .color(Theme.accent.opacity(0.3)))
                context.fill(shapes.normal, with: .color(Theme.accent.opacity(0.58)))
                context.fill(shapes.bright, with: .color(Theme.accent))
                context.fill(shapes.down, with: .color(Theme.bad))
            }
            .overlay(alignment: .topLeading) {
                if let hovered, shown.indices.contains(hovered) {
                    readout(shown[hovered]).barReadout(center: (CGFloat(hovered) + 0.5) * step, available: available)
                }
            }
            .overlay {
                // Only where a click does something: the rows of a list are
                // clicked themselves, and each gesture costs time to set up.
                if let onSelect {
                    Color.clear.contentShape(Rectangle()).gesture(SpatialTapGesture().onEnded { tap in
                        guard !shown.isEmpty else { return }
                        onSelect(shown[min(max(Int(tap.location.x / step), 0), shown.count - 1)].lastDay)
                    })
                }
            }
            .onContinuousHover { phase in
                if case .active(let point) = phase, !shown.isEmpty {
                    hovered = min(max(Int(point.x / step), 0), shown.count - 1)
                } else {
                    hovered = nil
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: summary))
        .accessibilityAddTraits(.isImage)
    }

    /// Everything of one colour. A list draws hundreds of cells in a frame,
    /// and five fills a strip cost far less than two for each of them.
    struct Shapes {
        var empty = Path(), pale = Path(), normal = Path(), bright = Path(), down = Path()
    }

    nonisolated static func shapes(_ cells: [Cell], step: CGFloat, height: CGFloat, hovered: Int?) -> Shapes {
        let width = max(step - (step >= 7 ? 3 : 2), 1.5), radius = min(width / 2, 2.5)
        var shapes = Shapes()
        for (index, cell) in cells.enumerated() {
            let x = CGFloat(index) * step
            guard cell.watchedSecs > 0 else {
                shapes.empty.addRoundedRect(in: CGRect(x: x, y: height - 3, width: width, height: 3), cornerSize: CGSize(width: min(width / 2, 1.5), height: 1.5))
                continue
            }
            // Side by side, not on top of each other: red over the accent
            // would have a violet edge.
            let red = redHeight(of: cell, in: height)
            let top = CGRect(x: x, y: 0, width: width, height: height - red)
            let topRadii = RectangleCornerRadii(topLeading: radius, bottomLeading: red > 0 ? 0 : radius, bottomTrailing: red > 0 ? 0 : radius, topTrailing: radius)
            if red < height {
                if isBarelyWatched(cell) {
                    shapes.pale.addRoundedRect(in: top, cornerRadii: topRadii)
                } else if index == cells.count - 1 || index == hovered {
                    shapes.bright.addRoundedRect(in: top, cornerRadii: topRadii)
                } else {
                    shapes.normal.addRoundedRect(in: top, cornerRadii: topRadii)
                }
            }
            if red > 0 {
                let upper = red < height ? 0 : radius
                shapes.down.addRoundedRect(
                    in: CGRect(x: x, y: height - red, width: width, height: red),
                    cornerRadii: RectangleCornerRadii(topLeading: upper, bottomLeading: radius, bottomTrailing: radius, topTrailing: upper)
                )
            }
        }
        return shapes
    }

    private func readout(_ cell: Cell) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: UptimeText.days(cell.start, cell.lastDay))
            if let percent = RangeSummary(upSecs: cell.upSecs, downSecs: cell.downSecs).uptimePercent {
                Text(verbatim: UptimeText.percent(percent)).foregroundStyle(.primary)
                if cell.downSecs > 0 {
                    let down = UptimeText.duration(cell.downSecs)
                    (isTotal ? Text("down \(down) in total") : Text("down \(down)")).foregroundStyle(Theme.bad)
                }
                if !isTotal { Text("watched \(UptimeText.duration(cell.watchedSecs))") }
            } else {
                Text("No checks")
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(Theme.muted)
    }

    // MARK: - What to draw

    /// A cell for each of the `count` days up to today, whether anything was
    /// recorded on it or not.
    nonisolated static func cells(_ days: [DayRecord], count: Int, now: Date = Date(), calendar: Calendar = .current) -> [Cell] {
        fill(blank(count: count, now: now, calendar: calendar), with: days)
    }

    /// The days themselves. Asking the calendar is what takes the time, so a
    /// list of domains asks once for all of them.
    nonisolated static func blank(count: Int, now: Date = Date(), calendar: Calendar = .current) -> [(key: Int, cell: Cell)] {
        let today = calendar.startOfDay(for: now)
        let starts = (0...count).compactMap { calendar.date(byAdding: .day, value: $0 + 1 - count, to: today) }
        return zip(starts, starts.dropFirst()).map { start, next in
            (calendar.dayKey(of: start), Cell(start: start, lastDay: start, lengthSecs: Int(min(next, now).timeIntervalSince(start))))
        }
    }

    /// Both oldest first.
    nonisolated static func fill(_ blank: [(key: Int, cell: Cell)], with days: [DayRecord]) -> [Cell] {
        var days = days[...]
        return blank.map { key, cell in
            days = days.drop { $0.day < key }
            guard let day = days.first, day.day == key else { return cell }
            var cell = cell
            cell.upSecs = day.upSecs
            cell.downSecs = day.downSecs
            return cell
        }
    }

    /// The strips of several domains as one, day by day. A domain counts on
    /// the days it was watched: before it was added it is no gap.
    nonisolated static func combined(_ strips: [[Cell]]) -> [Cell] {
        guard var sum = strips.first else { return [] }
        for index in sum.indices {
            sum[index].upSecs = 0
            sum[index].downSecs = 0
            sum[index].lengthSecs = 0
            for strip in strips where strip.indices.contains(index) && strip[index].watchedSecs > 0 {
                sum[index].upSecs += strip[index].upSecs
                sum[index].downSecs += strip[index].downSecs
                sum[index].lengthSecs += strip[index].lengthSecs
            }
        }
        return sum
    }

    /// Days per cell, so that each is at least 5.5 points wide.
    nonisolated static func mergeFactor(width: CGFloat, days: Int) -> Int {
        [1, 2, 3, 7, 14].first { width * CGFloat($0) / CGFloat(max(days, 1)) >= 5.5 } ?? 30
    }

    /// Counted back from today, which ends the last cell; the first may hold
    /// fewer days.
    nonisolated static func merged(_ cells: [Cell], by factor: Int) -> [Cell] {
        guard factor > 1 else { return cells }
        return stride(from: cells.count, to: 0, by: -factor).reversed().compactMap { end in
            let group = cells[max(end - factor, 0)..<end]
            guard var sum = group.first, let last = group.last else { return nil }
            for cell in group.dropFirst() {
                sum.upSecs += cell.upSecs
                sum.downSecs += cell.downSecs
                sum.lengthSecs += cell.lengthSecs
            }
            sum.lastDay = last.lastDay
            return sum
        }
    }

    /// By the share of the time watched, but never too little to see, and
    /// all of it from half on.
    nonisolated static func redHeight(of cell: Cell, in height: CGFloat) -> CGFloat {
        guard cell.downSecs > 0 else { return 0 }
        let share = CGFloat(cell.downSecs) / CGFloat(cell.watchedSecs)
        return share >= 0.5 ? height : max(4, (height * share).rounded())
    }

    nonisolated static func isBarelyWatched(_ cell: Cell) -> Bool {
        cell.watchedSecs * 2 < cell.lengthSecs
    }
}

extension Calendar {
    /// The day as the uptime history numbers it, like 20261229.
    nonisolated func dayKey(of date: Date) -> Int {
        let parts = dateComponents([.year, .month, .day], from: date)
        return (parts.year ?? 0) * 10_000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
    }

    nonisolated func date(ofDayKey key: Int) -> Date? {
        date(from: DateComponents(year: key / 10_000, month: key / 100 % 100, day: key % 100))
    }
}

extension View {
    /// Text above the bar it belongs to, centred on it, inside the width of
    /// all bars. An offset: alignment guides set inside an `if` never reach
    /// the overlay, and the text then lay across the bars.
    func barReadout(center: CGFloat, available: CGFloat) -> some View {
        fixedSize()
            .visualEffect { label, proxy in
                label.offset(
                    x: min(max(center - proxy.size.width / 2, 0), max(available - proxy.size.width, 0)).rounded(),
                    y: -proxy.size.height - 2
                )
            }
            .allowsHitTesting(false)
    }
}

/// Figures of the uptime history in the in-app language.
enum UptimeText {
    /// Two decimals, except for a full 100: "99.98%", "100%".
    static func percent(_ value: Double) -> String { percent(value, locale: AppLocale.formatLocale) }

    static func percent(_ value: Double, locale: Locale) -> String {
        value.formatted(.number.precision(.fractionLength(value == 100 ? 0 : 2)).locale(locale)) + "%"
    }

    /// The two largest units: "40 sec", "28 hrs 37 min", "3 days 4 hrs". No
    /// comma between them, as a duration stands in sentences that have some.
    static func duration(_ secs: Int, locale: Locale = AppLocale.formatLocale) -> String {
        let parts: [(Int, Duration.UnitsFormatStyle.Unit, Int)] = switch secs {
        case 1..<60: [(secs, .seconds, 1)]
        case ..<172_800: [(secs / 3_600, .hours, 3_600), (secs % 3_600 / 60, .minutes, 60)]
        default: [(secs / 86_400, .days, 86_400), (secs % 86_400 / 3_600, .hours, 3_600)]
        }
        let shown = parts.filter { $0.0 > 0 }
        return (shown.isEmpty ? parts.suffix(1) : shown).map { count, unit, length in
            Duration.seconds(count * length).formatted(.units(allowed: [unit], width: .abbreviated).locale(locale))
        }.joined(separator: " ")
    }

    /// "Fri 18 Dec", or "16 – 18 Dec" for several days.
    static func days(_ first: Date, _ last: Date) -> String {
        guard first != last else {
            return first.formatted(Date.FormatStyle(locale: AppLocale.formatLocale).weekday().day().month())
        }
        return (first..<last).formatted(Date.IntervalFormatStyle(locale: AppLocale.formatLocale).day().month())
    }

    /// "18 Dec at 14:05".
    static func moment(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: AppLocale.formatLocale).day().month().hour().minute())
    }
}

extension HistoryProgress {
    var title: Text { Text("Building history… \(done) of \(total) days") }
}

extension HistoryRange {
    /// Where the choice is kept, one for the Domains page and the page of a domain.
    static let storageKey = "historyRange"

    /// A year only once there is more than the 90 days to show.
    static func available(firstDay: Int?, selected: HistoryRange, now: Date = Date(), calendar: Calendar = .current) -> [HistoryRange] {
        let quarter = calendar.date(byAdding: .day, value: -90, to: now).map(calendar.dayKey(of:)) ?? 0
        return allCases.filter { $0 != .year || selected == .year || firstDay.map { $0 < quarter } ?? false }
    }

    /// All a strip of days says, for VoiceOver and to be copied: "Last 30
    /// days: 99.95% up, 2 incidents, down 21 min, watched 83% of the time".
    func spoken(_ summary: RangeSummary, incidents: Int) -> String {
        guard let percent = summary.uptimePercent, let watched = summary.watchedPercent else {
            return AppLocale.string("No checks in this period.")
        }
        let title = AppLocale.string(title), incidents = AppLocale.string("\(incidents) incidents")
        let up = UptimeText.percent(percent), down = UptimeText.duration(summary.downSecs)
        return AppLocale.string("\(title): \(up) up, \(incidents), down \(down), watched \(watched)% of the time")
    }

    func over(_ percent: Text) -> Text {
        switch self {
        case .day: Text("\(percent) over 24 hours")
        case .week: Text("\(percent) over 7 days")
        case .month: Text("\(percent) over 30 days")
        case .quarter: Text("\(percent) over 90 days")
        case .year: Text("\(percent) over a year")
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .day: "Last 24 hours"
        case .week: "Last 7 days"
        case .month: "Last 30 days"
        case .quarter: "Last 90 days"
        case .year: "Last year"
        }
    }

    var shortTitle: LocalizedStringResource {
        switch self {
        case .day: "24 h"
        case .week: "7 d"
        case .month: "30 d"
        case .quarter: "90 d"
        case .year: "1 y"
        }
    }

    func watched(_ percent: Int) -> LocalizedStringResource {
        switch self {
        case .day: "Watched \(percent)% of the last 24 hours"
        case .week: "Watched \(percent)% of the last 7 days"
        case .month: "Watched \(percent)% of the last 30 days"
        case .quarter: "Watched \(percent)% of the last 90 days"
        case .year: "Watched \(percent)% of the last year"
        }
    }
}
