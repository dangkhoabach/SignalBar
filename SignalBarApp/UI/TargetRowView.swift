import SignalBarCore
import SwiftUI

/// One domain: its day of checks as bars, its latest answer, and how long
/// its certificate lasts.
struct TargetRowView: View {
    let overview: TargetOverview
    let timeline: DayTimeline?
    /// A longer range, whose days take the place of the bars.
    let history: RangeOverview?
    let viewModel: OverviewViewModel
    /// The list's width, which decides how much room the name gets.
    let listWidth: CGFloat
    /// From Settings: a certificate with this many days left is in orange.
    let sslWarningDays: Int
    let onViewDetails: () -> Void

    static let height: CGFloat = 62

    private var status: TargetStatus { TargetStatus(overview: overview) }
    private var targetId: Int64 { overview.target.id ?? -1 }
    private var days: RangeOverview.Row? { history?.rows[targetId] }
    private var isChecking: Bool { viewModel.checkingIds.contains(targetId) }

    /// Days need more room than the bars of 24 hours; where the window has
    /// little, they get the certificate's, which the domain's page has too.
    private var isTight: Bool { history != nil && listWidth < 600 }

    var body: some View {
        HStack(spacing: isTight ? 12 : 18) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(overview.target.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(status == .disabled ? Theme.muted : .primary)
                    if overview.target.alertsMuted {
                        Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(Theme.muted)
                            .help("Alerts are muted")
                            .accessibilityLabel("Alerts are muted")
                    }
                }
                Text(verbatim: Self.address(overview.target.url)).help(overview.target.url).font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            .lineLimit(1)
            .frame(width: min(max(listWidth * 0.19, 120), 230), alignment: .leading)

            Group {
                if let history, let days {
                    DayStrip(cells: days.cells, summary: Text(verbatim: history.stripLabel))
                } else if history == nil, let timeline {
                    CheckBars(timeline: timeline)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
            .frame(height: 30)

            VStack(alignment: .trailing, spacing: 1) {
                latest
                if history != nil {
                    uptimeOfRange
                } else if let uptime = overview.uptime24hPct {
                    Text(verbatim: "\(uptime.formatted(.number.precision(.fractionLength(0...1)).rounded(rule: .down).locale(AppLocale.formatLocale)))%")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.muted)
                        .help("Uptime (24h)")
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: history == nil ? 100 : 108, alignment: .trailing)

            if !isTight { certificate.frame(width: 66, alignment: .trailing) }

            Menu { actions } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .foregroundStyle(Theme.muted)
            .fixedSize()
            .accessibilityLabel("More for \(overview.target.name)")
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        // A fixed height, so List has the row's real height on the very first
        // frame: with an estimate, rows overlapped until a scroll laid them
        // out again.
        .frame(height: Self.height)
        .contentShape(Rectangle())
        // `.simultaneousGesture`, not `.gesture`/`.onTapGesture(count: 2)`:
        // the latter is *exclusive* and forces SwiftUI to make List's own
        // single-click-to-select gesture wait out the double-click
        // disambiguation window before committing (the original delay +
        // inconsistent selection-color bug). A simultaneous gesture is
        // recognized alongside List's selection instead of competing with
        // it for priority, so a single click still selects immediately and
        // a second one additionally opens the detail view.
        .simultaneousGesture(TapGesture(count: 2).onEnded { onViewDetails() })
        .contextMenu { actions }
    }

    /// Without the "https://" nearly every address has; "http://" stays, as it
    /// says the domain is watched without encryption.
    nonisolated static func address(_ url: String) -> String {
        guard url.lowercased().hasPrefix("https://") else { return url }
        let rest = url.dropFirst(8)
        return String(rest.hasSuffix("/") ? rest.dropLast() : rest)
    }

    /// The latest answer, or the word for why there is none.
    @ViewBuilder
    private var latest: some View {
        if isChecking {
            ProgressView().controlSize(.small).accessibilityLabel("Checking")
        } else {
            Group {
                if status == .up, let ms = overview.latestCheck?.responseTimeMs {
                    Text(verbatim: "\(ms) ms").accessibilityLabel(Text(status.localizedLabel) + Text(verbatim: ", \(ms) ms"))
                } else {
                    Text(status.localizedLabel).foregroundStyle(status == .up ? Color.primary : status.color)
                }
            }
            .font(.system(size: 15, weight: .semibold))
        }
    }

    /// With how much of the range was watched, when that is not nearly all:
    /// 100% of two hours is not 100% of a month.
    @ViewBuilder
    private var uptimeOfRange: some View {
        if let summary = days?.summary, let percent = summary.uptimePercent {
            HStack(spacing: 4) {
                Text(verbatim: UptimeText.percent(percent))
                if let watched = summary.watchedPercent, watched < 95 {
                    Image(systemName: "eye").font(.system(size: 9.5))
                        .accessibilityLabel(Text(verbatim: history?.watchedLabel ?? ""))
                    Text(verbatim: "\(watched)%")
                }
            }
            .font(.system(size: 11.5)).foregroundStyle(Theme.muted)
            .help(Text(verbatim: history?.uptimeHelp ?? ""))
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var certificate: some View {
        if let expiry = overview.sslStatus?.expiryDate {
            let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: Date()),
                                                       to: Calendar.current.startOfDay(for: expiry)).day ?? 0
            let isUrgent = days <= sslWarningDays
            VStack(alignment: .trailing, spacing: 1) {
                Text("\(days) d")
                    .font(.system(size: 13, weight: isUrgent ? .semibold : .regular))
                    .foregroundStyle(days < 0 ? Theme.bad : isUrgent ? Theme.warning : Theme.text2)
                Text(days < 0 ? "SSL expired" : "SSL left").font(.system(size: 11.5)).foregroundStyle(Theme.muted)
            }
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .help("SSL: \(AppLocale.date(expiry, .abbreviated, time: .omitted))")
            .accessibilityElement(children: .combine)
        } else {
            Text(verbatim: "—").foregroundStyle(Theme.muted)
                .help("No SSL certificate read")
                .accessibilityLabel("No SSL certificate read")
        }
    }

    /// The same actions in the ⋯ menu and on a right click.
    @ViewBuilder
    private var actions: some View {
        Button("View Details") { onViewDetails() }
        Button("Check Now") { viewModel.checkNow(id: targetId) }
            .disabled(isChecking)
        Divider()
        if overview.target.alertsMuted {
            Button("Unmute Alerts") { viewModel.setMuted(false, id: targetId) }
        } else {
            Button("Mute Alerts") { viewModel.setMuted(true, id: targetId) }
        }
        Menu("Pause") {
            Button("30 minutes") { viewModel.pause(id: targetId, duration: 30 * 60) }
            Button("1 hour") { viewModel.pause(id: targetId, duration: 60 * 60) }
            Button("4 hours") { viewModel.pause(id: targetId, duration: 4 * 60 * 60) }
            Button("24 hours") { viewModel.pause(id: targetId, duration: 24 * 60 * 60) }
            Button("Indefinitely") { viewModel.pause(id: targetId, duration: nil) }
        }
        if overview.target.isPaused() {
            Button("Resume") { viewModel.resume(id: targetId) }
        }
        Button(overview.target.enabled ? "Disable" : "Enable") { viewModel.toggleEnabled(overview) }
        Menu("Tools") {
            Button("Ping") { AppNavigationState.shared.openTool(.ping, target: ToolTarget.host(from: overview.target.url)) }
            Button("Traceroute") { AppNavigationState.shared.openTool(.traceroute, target: ToolTarget.host(from: overview.target.url)) }
            Button("Check HTTP") { AppNavigationState.shared.openTool(.http, target: overview.target.url) }
            Button("DNS Lookup") { AppNavigationState.shared.openTool(.dns, target: ToolTarget.host(from: overview.target.url)) }
            Button("Whois") { AppNavigationState.shared.openTool(.whois, target: ToolTarget.host(from: overview.target.url)) }
        }
        Divider()
        Button("Edit…") { viewModel.editingTarget = overview.target }
        Button(role: .destructive) { viewModel.pendingDeleteId = targetId } label: { Text("Delete") }
    }
}
