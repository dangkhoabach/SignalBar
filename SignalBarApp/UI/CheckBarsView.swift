import SignalBarCore
import SwiftUI

/// Response times drawn as heights, on one scale for every domain, so a tall
/// bar means slow in any row. Logarithmic: 40 ms and 200 ms differ clearly,
/// and one check of several seconds doesn't flatten the rest.
enum LatencyScale {
    private static let floorMs = 10.0
    private static let ceilingMs = 3000.0

    /// 0.12 for the fastest answers up to 1 at three seconds.
    static func fraction(ms: Double) -> Double {
        let clamped = min(max(ms, floorMs), ceilingMs)
        return 0.12 + 0.88 * log(clamped / floorMs) / log(ceilingMs / floorMs)
    }
}

/// A day of checks as bars, oldest first: height is the response time, red
/// and full height is a failure, and time without checks is left blank.
struct CheckBars: View {
    let timeline: DayTimeline
    var showsReadout = true

    @State private var hovered: Int?

    /// Bars per day that fit, each a whole number of slots.
    nonisolated static func mergeFactor(width: CGFloat, slots: Int = DayTimeline.slotCount) -> Int {
        for factor in [1, 2] where width / CGFloat(slots / factor) >= 5.5 { return factor }
        return 3
    }

    var body: some View {
        GeometryReader { proxy in
            let day = timeline.merged(by: Self.mergeFactor(width: proxy.size.width, slots: timeline.slots.count))
            let available = proxy.size.width
            let step = available / CGFloat(max(day.slots.count, 1))
            Canvas { context, size in
                let width = max(step - (step >= 7 ? 3 : 2), 1.5)
                // The last hour stands out from the rest of the day.
                let recent = day.slots.count - Int((3600 / day.slotLength).rounded(.up))
                for (index, slot) in day.slots.enumerated() where !slot.isEmpty {
                    let height = Self.height(of: slot) * size.height
                    let bar = CGRect(x: CGFloat(index) * step, y: size.height - height, width: width, height: height)
                    let color = slot.failures > 0 ? Theme.bad
                        : index >= recent || index == hovered ? Theme.accent : Theme.accent.opacity(0.58)
                    context.fill(Path(roundedRect: bar, cornerRadius: min(width / 2, 2.5)), with: .color(color))
                }
            }
            .overlay(alignment: .topLeading) {
                if showsReadout, let hovered, day.slots.indices.contains(hovered) {
                    // Above the bars, centred on its own. An offset: alignment
                    // guides set inside an `if` never reach the overlay, and
                    // the text then lay across the bars.
                    let center = (CGFloat(hovered) + 0.5) * step
                    readout(day, hovered)
                        .fixedSize()
                        .visualEffect { label, proxy in
                            label.offset(
                                x: min(max(center - proxy.size.width / 2, 0), max(available - proxy.size.width, 0)).rounded(),
                                y: -proxy.size.height - 2
                            )
                        }
                        .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                guard showsReadout else { return }
                if case .active(let point) = phase {
                    hovered = min(max(Int(point.x / step), 0), day.slots.count - 1)
                } else {
                    hovered = nil
                }
            }
        }
        .accessibilityElement()
        // One label: a drawing's separate value never reaches VoiceOver.
        .accessibilityLabel(Text("Checks in the last 24 hours") + Text(verbatim: ": ") + summary)
        .accessibilityAddTraits(.isImage)
    }

    nonisolated static func height(of slot: CheckSlot) -> Double {
        slot.failures > 0 ? 1 : slot.averageMs.map(LatencyScale.fraction) ?? 0.12
    }

    private func readout(_ day: DayTimeline, _ index: Int) -> some View {
        let slot = day.slots[index]
        let interval = day.interval(ofSlot: index)
        return HStack(spacing: 5) {
            Text(interval.start..<interval.end, format: .interval.hour().minute())
            if slot.isEmpty {
                Text("No checks")
            } else if slot.failures > 0 {
                Text("\(slot.failures) of \(slot.checks) failed").foregroundStyle(Theme.bad)
            } else if let average = slot.averageMs {
                Text(verbatim: "\(Int(average.rounded())) ms").foregroundStyle(.primary)
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(Theme.muted)
    }

    private var summary: Text {
        let day = CheckSlotTotals(timeline)
        if day.checks == 0 { return Text("No checks") }
        if day.failures == 0 { return Text("\(day.checks) checks, none failed") }
        return Text("\(day.failures) of \(day.checks) failed")
    }
}

/// What a whole day adds up to, for VoiceOver.
struct CheckSlotTotals {
    let checks: Int
    let failures: Int

    init(_ timeline: DayTimeline) {
        checks = timeline.slots.reduce(0) { $0 + $1.checks }
        failures = timeline.slots.reduce(0) { $0 + $1.failures }
    }
}
