import SignalBarCore
import SwiftUI

/// A domain that is down, on top of the list with what to do about it.
struct DownBanner: View {
    let overview: TargetOverview
    let outage: Outage?
    let viewModel: OverviewViewModel
    let onViewDetails: () -> Void

    @Environment(\.locale) private var locale

    private var isChecking: Bool { viewModel.checkingIds.contains(overview.id) }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Theme.bad)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    words.frame(minWidth: 280, maxWidth: .infinity, alignment: .leading)
                    actions
                }
                VStack(alignment: .leading, spacing: 10) {
                    words
                    actions
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.badSoft, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onViewDetails)
        .accessibilityElement(children: .contain)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Counted again every minute: nothing else redraws it while the
            // domain stays down between two checks. Minutes of the outage, not
            // of the clock, or the banner runs up to a minute behind the menu
            // bar panel; the half second keeps a full minute from reading as
            // 59.99 seconds.
            TimelineView(.periodic(from: (outage?.since ?? .now).addingTimeInterval(0.5), by: 60)) { context in
                title(now: context.date).font(.system(size: 14, weight: .semibold))
            }
            detail
                .font(.callout)
                .foregroundStyle(Theme.text2)
                .lineLimit(2)
        }
    }

    private func title(now: Date) -> Text {
        let name = overview.target.name
        guard let outage, let duration = DomainSummary.duration(since: outage.since, now: now, locale: locale) else {
            return Text("\(name) is down")
        }
        return Text("\(name) is down for \(duration)")
    }

    private var detail: Text {
        let error = overview.latestCheck?.errorMessage.map(CheckFailure.describe) ?? overview.latestCheck?.statusCode.map { "HTTP \($0)" } ?? overview.target.url
        guard let answered = outage?.lastAnswerAt else { return Text(verbatim: error) }
        let isToday = Calendar.current.isDateInToday(answered)
        let time = Text(answered, format: isToday ? .dateTime.hour().minute() : .dateTime.day().month().hour().minute())
        return Text(verbatim: error + (error.hasSuffix(".") ? " " : ". ")) + Text("Last answer at \(time).")
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.setMuted(!overview.target.alertsMuted, id: overview.id)
            } label: {
                overview.target.alertsMuted ? Label("Unmute", systemImage: "bell") : Label("Mute", systemImage: "bell.slash")
            }
            .help(overview.target.alertsMuted ? "Send alerts about this domain again" : "Send no alerts about this domain until you unmute it. Checks go on.")
            Button {
                AppNavigationState.shared.openTool(.traceroute, target: ToolTarget.host(from: overview.target.url))
            } label: {
                Label("Trace", systemImage: "point.3.connected.trianglepath.dotted")
            }
            .help("Trace the route to this domain in Tools")
            Button {
                viewModel.checkNow(id: overview.id)
            } label: {
                Label("Check Now", systemImage: "arrow.clockwise")
            }
            .disabled(isChecking)
        }
        .labelStyle(.titleAndIcon)
        .glassButton()
        .fixedSize()
    }
}
