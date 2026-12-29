import SignalBarCore
import SwiftUI

/// Calendar days as cells of one height, oldest first: red is the share of
/// the day a domain was down, paler means little of the day was watched, and
/// a day without a single check is only a short line.
struct DayStrip: View {
    let cells: [Cell]
    /// The whole strip in words; a drawing's separate value never reaches VoiceOver.
    let summary: Text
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
                let width = max(step - (step >= 7 ? 3 : 2), 1.5)
                for (index, cell) in shown.enumerated() {
                    let isBright = index == shown.count - 1 || index == hovered
                    draw(cell, in: CGRect(x: CGFloat(index) * step, y: 0, width: width, height: size.height), isBright: isBright, context)
                }
            }
            .overlay(alignment: .topLeading) {
                if let hovered, shown.indices.contains(hovered) {
                    readout(shown[hovered]).barReadout(center: (CGFloat(hovered) + 0.5) * step, available: available)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let point) = phase, !shown.isEmpty {
                    hovered = min(max(Int(point.x / step), 0), shown.count - 1)
                } else {
                    hovered = nil
                }
            }
            .gesture(SpatialTapGesture().onEnded { tap in
                guard !shown.isEmpty else { return }
                onSelect?(shown[min(max(Int(tap.location.x / step), 0), shown.count - 1)].lastDay)
            }, isEnabled: onSelect != nil)
        }
        .accessibilityElement()
        .accessibilityLabel(summary)
        .accessibilityAddTraits(.isImage)
    }

    private func draw(_ cell: Cell, in rect: CGRect, isBright: Bool, _ context: GraphicsContext) {
        guard cell.watchedSecs > 0 else {
            let line = CGRect(x: rect.minX, y: rect.maxY - 3, width: rect.width, height: 3)
            return context.fill(Path(roundedRect: line, cornerRadius: 1.5), with: .color(Theme.line))
        }
        var context = context
        context.clip(to: Path(roundedRect: rect, cornerRadius: min(rect.width / 2, 2.5)))
        let opacity = Self.isBarelyWatched(cell) ? 0.3 : isBright ? 1 : 0.58
        context.fill(Path(rect), with: .color(Theme.accent.opacity(opacity)))
        let red = Self.redHeight(of: cell, in: rect.height)
        if red > 0 {
            // Its own ground first: over the accent the red would turn violet.
            let part = CGRect(x: rect.minX, y: rect.maxY - red, width: rect.width, height: red)
            context.fill(Path(part), with: .color(Theme.bad))
        }
    }

    private func readout(_ cell: Cell) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: UptimeText.days(cell.start, cell.lastDay))
            if let percent = RangeSummary(upSecs: cell.upSecs, downSecs: cell.downSecs).uptimePercent {
                Text(verbatim: UptimeText.percent(percent)).foregroundStyle(.primary)
                if cell.downSecs > 0 {
                    Text("down \(UptimeText.duration(cell.downSecs))").foregroundStyle(Theme.bad)
                }
                Text("watched \(UptimeText.duration(cell.watchedSecs))")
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
        let records = Dictionary(days.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        let today = calendar.startOfDay(for: now)
        return (0..<count).compactMap { index in
            guard let start = calendar.date(byAdding: .day, value: index + 1 - count, to: today),
                  let next = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            let record = records[calendar.dayKey(of: start)]
            return Cell(
                start: start, lastDay: start, upSecs: record?.upSecs ?? 0, downSecs: record?.downSecs ?? 0,
                lengthSecs: Int(min(next, now).timeIntervalSince(start))
            )
        }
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
    static func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(value == 100 ? 0 : 2)).locale(AppLocale.formatLocale)) + "%"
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

extension HistoryRange {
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
