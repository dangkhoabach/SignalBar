import SignalBarCore
import SwiftUI

/// The way from this Mac to the internet, hop by hop, with what each stretch
/// adds: where it is slow, or where it stops.
struct RoutePathCard: View {
    @Bindable private var model = ConnectionViewModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            header
            route
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    // MARK: - Verdict

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(tint.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 19, weight: .bold))
                Text(explanation).foregroundStyle(Theme.muted)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            HStack(spacing: 8) { tags }
        }
    }

    private var title: LocalizedStringKey {
        switch model.reachability {
        case .checking: "Checking the connection…"
        case .online: "Connected to the internet"
        case .noInternet: "Connected, but the internet can't be reached"
        case .offline: "Not connected"
        }
    }

    private var explanation: LocalizedStringKey {
        switch model.reachability {
        case .checking: "Asking the router, the provider and the internet."
        case .offline: "No Wi-Fi or cable connects this Mac to a network."
        case .noInternet: "The path below shows where answers stop."
        case .online:
            switch model.slowStretch {
            case .localNetwork: "Slow before the router: the Wi-Fi or the local network is the problem."
            case .provider: "Slow at the provider: the router answers quickly, the provider's network doesn't."
            case .beyond: "Slow past the provider: the local network and the provider answer quickly."
            case nil: "Everything between this Mac and the web answers."
            }
        }
    }

    private var icon: String {
        switch model.reachability {
        case .checking: "ellipsis"
        case .online: "checkmark"
        case .noInternet: "exclamationmark.triangle"
        case .offline: "wifi.slash"
        }
    }

    private var tint: Color {
        switch model.reachability {
        case .checking: Theme.muted
        case .online: Theme.good
        case .noInternet: Theme.warning
        case .offline: Theme.bad
        }
    }

    @ViewBuilder
    private var tags: some View {
        let status = model.status
        if !status.local.tunnels.isEmpty { ConnectionTag(text: "VPN on", systemImage: "lock", tint: Theme.accent) }
        if status.local.proxies.isActive { ConnectionTag(text: "Proxy", systemImage: "arrow.triangle.branch", tint: Theme.accent) }
        if status.path?.isExpensive == true { ConnectionTag(text: "Metered", systemImage: "dollarsign.circle") }
        if status.path?.isConstrained == true { ConnectionTag(text: "Low Data Mode", systemImage: "tortoise") }
        if let primary = status.local.primary {
            if primary.ipv6.contains(where: { $0.kind != .linkLocal }) {
                ConnectionTag(text: "IPv6")
            } else {
                ConnectionTag(text: "IPv4 only")
            }
        }
    }

    // MARK: - Route

    private struct Hop {
        var title: Text
        var subtitle: String?
        var systemImage: String
    }

    private var hops: [Hop] {
        let status = model.status
        let address = status.publicIPv4 ?? status.publicIPv6
        let middle: Hop = status.local.vpnCarriesAllTraffic
            ? Hop(title: Text("VPN"), subtitle: status.local.tunnels.first?.serviceName ?? status.local.tunnels.first?.name, systemImage: "lock.shield")
            : Hop(title: address?.holder.map { Text(verbatim: $0) } ?? Text("Provider"),
                  subtitle: address?.asn.map { "AS\($0)" } ?? status.providerHop?.description, systemImage: "antenna.radiowaves.left.and.right")
        return [
            Hop(title: Text("This Mac"), subtitle: status.local.primary?.ipv4?.description, systemImage: "laptopcomputer"),
            Hop(title: Text("Router"), subtitle: status.local.primary?.router, systemImage: "wifi.router"),
            middle,
            Hop(title: Text("Internet"), subtitle: model.primaryPublicIP, systemImage: "globe"),
        ]
    }

    private var route: some View {
        let hops = hops
        let legs = model.reachability == .offline ? Array(repeating: RouteLeg.broken, count: 3) : model.routeLegs
        return HStack(alignment: .top, spacing: 8) {
            ForEach(hops.indices, id: \.self) { index in
                if index > 0 {
                    leg(legs[index - 1], note: note(index - 1), isSlow: slowLeg == index - 1,
                        label: Text("\(hops[index - 1].title) to \(hops[index].title)"))
                }
                node(hops[index], isMac: index == 0)
            }
        }
    }

    private var slowLeg: Int? {
        switch model.slowStretch {
        case .localNetwork: 0
        case .provider: 1
        case .beyond: 2
        case nil: nil
        }
    }

    private func node(_ hop: Hop, isMac: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: hop.systemImage)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(isMac ? Theme.onAccent : .primary)
                .frame(width: 58, height: 58)
                .background(isMac ? Theme.accent : Theme.well, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                .accessibilityHidden(true)
            VStack(spacing: 1) {
                hop.title.font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(verbatim: hop.subtitle ?? "—").font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.muted)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .minimumScaleFactor(0.75)
        }
        .frame(minWidth: 72, idealWidth: 124, maxWidth: 140)
        .accessibilityElement(children: .combine)
    }

    private func leg(_ leg: RouteLeg, note: Text?, isSlow: Bool, label: Text) -> some View {
        let color = leg == .broken ? Theme.bad : isSlow ? Theme.warning : leg == .unknown ? Theme.muted.opacity(0.5) : Theme.accent
        return VStack(spacing: 6) {
            reading(leg)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(leg == .broken ? Theme.bad : leg == .unknown ? Theme.muted : isSlow ? Theme.warning : .primary)
            LegLine().stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: leg.isMeasured ? [] : [1, 7]))
                .frame(height: 3)
            // Left out where it would be cut: half a note says nothing.
            ViewThatFits(in: .horizontal) {
                (note ?? Text(verbatim: " ")).fixedSize(horizontal: true, vertical: false)
                Text(verbatim: " ")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(Theme.muted)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(minWidth: 44, maxWidth: .infinity)
        .frame(height: 58)
        .help(help(leg))
        .accessibilityElement()
        .accessibilityLabel(label + Text(verbatim: ": ") + reading(leg))
        .accessibilityAddTraits(.isImage)
    }

    private func reading(_ leg: RouteLeg) -> Text {
        switch leg {
        case .measured(let ms, _): ms < 0.1 ? Text(verbatim: "< 0.1 ms") : Text(verbatim: formatMilliseconds(ms))
        case .unknown: Text(verbatim: "—")
        case .broken: Text("No answer")
        }
    }

    private func help(_ leg: RouteLeg) -> LocalizedStringKey {
        switch leg {
        case .measured(_, 0): "What this stretch adds to a round trip"
        case .measured: "What the way from the last hop that answered adds to a round trip"
        case .unknown: "This hop doesn't answer pings"
        case .broken: "Nothing answers from here on"
        }
    }

    private func note(_ leg: Int) -> Text? {
        let status = model.status
        switch leg {
        case 0:
            if status.path?.kind == .wifi, let rate = model.wifi?.transmitRateMbps {
                return Text(verbatim: "Wi-Fi · \(Int(rate)) Mbps")
            }
            return status.local.primary?.linkSpeedBitsPerSecond.map { Text(verbatim: formatBitRate(Double($0))) }
                ?? status.local.primary?.serviceName.map { Text(verbatim: $0) }
        case 1:
            switch status.natLayout {
            case .single: return Text("one NAT")
            case .double: return Text("double NAT")
            case .carrierGrade: return Text("carrier NAT")
            case .unknown: return nil
            }
        default:
            return (status.publicIPv4 ?? status.publicIPv6)?.colo.map { Text("edge \($0)") }
        }
    }
}

private extension RouteLeg {
    var isMeasured: Bool {
        if case .measured = self { true } else { false }
    }
}

private struct LegLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX + 1.5, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX - 1.5, y: rect.midY))
        }
    }
}

/// "Updated 55 seconds ago", counting on its own.
struct UpdatedLabel: View {
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { _ in
            Text("Updated \(date, format: .relative(presentation: .named))")
                .font(.callout)
                .foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 6)
    }
}
