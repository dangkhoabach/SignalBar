import SignalBarCore
import SwiftUI

/// The icon's pulse, drawn from real checks: one beat per hour, as tall as
/// that hour's average response time over every domain. An hour without
/// checks is a gap, and an hour in which nothing answered is a flat red line.
struct HeartbeatView: View {
    let timeline: DayTimeline?
    /// Changes with every new check; the dot at the end answers with a ring.
    let lastCheckedAt: Date?
    var isDown = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Beat: Equatable {
        case pulse(Double)
        case flat
        case none
    }

    /// The last `count` hours, oldest first.
    nonisolated static func beats(_ timeline: DayTimeline, count: Int) -> [Beat] {
        let hours = timeline.merged(by: 3600 / DayTimeline.slotSecs).slots.suffix(count)
        return hours.map { hour in
            if hour.isEmpty { return .none }
            return hour.averageMs.map { .pulse(LatencyScale.fraction(ms: $0)) } ?? .flat
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let tail: CGFloat = 26
            let count = min(max(Int((proxy.size.width - tail) / 74), 3), 12)
            let beats = timeline.map { Self.beats($0, count: count) } ?? Array(repeating: .none, count: count)
            let step = (proxy.size.width - tail) / CGFloat(count)
            let baseline = proxy.size.height * 0.62
            Canvas { context, size in
                let style = StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
                for (index, beat) in beats.enumerated() {
                    let x = CGFloat(index) * step
                    context.stroke(Self.path(beat, from: x, width: step, baseline: baseline, height: size.height),
                                   with: .color(beat == .flat ? Theme.bad : Theme.accent), style: style)
                }
                if beats.last != Beat.none {
                    var end = Path()
                    end.move(to: CGPoint(x: CGFloat(count) * step, y: baseline))
                    end.addLine(to: CGPoint(x: size.width - tail / 2, y: baseline))
                    context.stroke(end, with: .color(beats.last == .flat ? Theme.bad : Theme.accent), style: style)
                }
            }
            .overlay {
                dot.position(x: proxy.size.width - tail / 2, y: baseline)
            }
            .help("Average response time in each of the last \(count) hours")
        }
        .accessibilityHidden(true)
    }

    private var dot: some View {
        let color = isDown ? Theme.bad : Theme.accent
        return Circle().fill(color).frame(width: 16, height: 16)
            .background {
                Circle().stroke(color.opacity(0.35), lineWidth: 2).frame(width: 25, height: 25)
            }
            .background {
                if !reduceMotion {
                    Circle().stroke(color, lineWidth: 2).frame(width: 25, height: 25)
                        .phaseAnimator([0.0, 1.0], trigger: lastCheckedAt) { ring, phase in
                            ring.scaleEffect(1 + phase * 0.9).opacity(phase == 0 ? 0 : 0.5 * (1 - phase))
                        } animation: { $0 == 0 ? nil : .easeOut(duration: 0.9) }
                }
            }
    }

    /// One beat in the proportions of the icon's: a small rise, the spike,
    /// the drop below the line and the way back.
    private static func path(_ beat: Beat, from x: CGFloat, width: CGFloat, baseline: CGFloat, height: CGFloat) -> Path {
        var path = Path()
        guard beat != .none else { return path }
        path.move(to: CGPoint(x: x, y: baseline))
        if case .pulse(let level) = beat {
            let rise = baseline * (0.25 + 0.7 * level)
            let unit = width / 74
            for (dx, dy) in [(22.0, 0.0), (28, -0.18), (34, 0), (41, -1), (50, 0.41), (58, -0.18), (64, 0)] {
                path.addLine(to: CGPoint(x: x + dx * unit, y: baseline + dy * rise))
            }
        }
        path.addLine(to: CGPoint(x: x + width, y: baseline))
        return path
    }
}
