import AppKit
import Charts
import SignalBarCore
import SwiftUI

/// Network › Connection: how this Mac reaches the internet.
struct ConnectionView: View {
    @Bindable private var model = ConnectionViewModel.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    RoutePathCard()
                    if model.status.refreshedAt == nil {
                        // Not the cards themselves: empty, they would say
                        // there is no network and no VPN.
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: 16) {
                                VStack(spacing: 16) { internetSkeleton; dnsSkeleton }
                                macSkeleton
                            }
                            .frame(minWidth: 720)
                            VStack(spacing: 16) { internetSkeleton; macSkeleton; dnsSkeleton }
                        }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: 16) {
                                VStack(spacing: 16) { InternetCard(); DNSCard(); VPNProxyCard() }
                                VStack(spacing: 16) { ThisMacCard(); if model.wifi != nil { WiFiCard() } }
                            }
                            .frame(minWidth: 720)
                            VStack(spacing: 16) {
                                InternetCard(); ThisMacCard()
                                if model.wifi != nil { WiFiCard() }
                                DNSCard(); VPNProxyCard()
                            }
                        }
                    }
                    QualityCard()
                    PublicIPHistoryCard()
                }
                .padding(20)
            }
            .themedPage()
            .pageTitle("Connection")
            .toolbar {
                if let refreshed = model.status.refreshedAt {
                    ToolbarItem { UpdatedLabel(date: refreshed) }.withoutGlass()
                }
                ToolbarItem {
                    if model.status.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                            .help("Read everything again")
                    }
                }
            }
        }
        .onAppear { model.startLive() }
        .onDisappear { model.stopLive() }
    }

    private var internetSkeleton: some View {
        ConnectionCard(title: "Internet") { skeletonRows(("Public IPv4", 14), ("Public IPv6", 24), ("Provider", 24), ("Country", 9), ("NAT", 40)) }
    }

    private var macSkeleton: some View {
        ConnectionCard(title: "This Mac") {
            skeletonRows(("Interface", 11), ("IPv4", 15), ("Subnet mask", 13), ("Router", 11), ("IPv6", model.status.path?.hasIPv6 == true ? 46 : 11), ("MAC address", 18), ("MTU", 4))
        }
    }

    private var dnsSkeleton: some View {
        ConnectionCard(title: "DNS") { skeletonRows(("Servers", 14), ("Set by", 17)) }
    }

    /// Each row's label and about how long its value is, so the page picks
    /// one or two columns as it will with the values.
    private func skeletonRows(_ rows: (label: LocalizedStringKey, length: Int)...) -> some View {
        // The labels are already right, so only the values fade: they lie
        // over rows that hold the labels, the lines and the space.
        let values = VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                ConnectionRow(label: row.label, valueOnly: true) { placeholder(row.length) }
            }
        }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                ConnectionRow(label: row.label) { placeholder(row.length).hidden() }
            }
        }
        .overlay { values.skeleton() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Loading"))
    }

    private func placeholder(_ length: Int) -> some View {
        Text(verbatim: String(repeating: "0", count: length)).redacted(reason: .placeholder)
    }
}

// MARK: - Building blocks

/// The chart colours, in fixed order: the first three categorical slots,
/// each stepped for light and dark (checked for colour-blind separation).
enum ConnectionChartColor {
    static let first = Theme.accent
    static let second = Color(light: 0xEB6834, dark: 0xD95926)
    static let third = Color(light: 0x16966A, dark: 0x199E70)
}

struct ConnectionCard<Content: View>: View {
    let title: LocalizedStringKey
    var note: LocalizedStringKey?
    /// Rows bring their own spacing; anything else on the card needs a margin.
    var isRows = true
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).font(.system(size: 14, weight: .semibold))
                if let note { Text(note).font(.callout).foregroundStyle(Theme.muted) }
            }
            .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: isRows ? 0 : 12) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.top, isRows ? 3 : 14)
                .padding(.bottom, isRows ? 0 : 14)
                .cardSurface()
        }
    }
}

/// A label, its value, and a copy button for values worth pasting elsewhere.
/// A hairline sets it apart from the row above.
struct ConnectionRow<Value: View>: View {
    let label: LocalizedStringKey
    var copyText: String?
    /// Keeps the place of the label and the line, and draws neither.
    var valueOnly = false
    @ViewBuilder var value: Value

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.callout).foregroundStyle(Theme.muted).frame(width: 112, alignment: .leading)
                .opacity(valueOnly ? 0 : 1)
            value.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if let copyText {
                Button { ConnectionViewModel.copy(copyText) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.muted)
                    .help("Copy")
                    .accessibilityLabel("Copy")
            }
        }
        .padding(.vertical, 9)
        // The last row's line falls on the card's own edge.
        .overlay(alignment: .bottom) { Rectangle().fill(valueOnly ? .clear : Theme.line).frame(height: 1) }
    }
}

extension ConnectionRow where Value == AnyView {
    /// A plain text value; "—" when there is none.
    init(_ label: LocalizedStringKey, _ text: String?, copy: Bool = false, monospaced: Bool = false) {
        self.label = label
        self.copyText = copy ? text : nil
        let shown = Text(verbatim: text ?? "—")
        self.value = AnyView(shown.font(monospaced ? .body.monospacedDigit() : .body).foregroundStyle(text == nil ? .secondary : .primary))
    }
}

struct ConnectionTag: View {
    let text: LocalizedStringKey
    var systemImage: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.14), in: Capsule())
        .foregroundStyle(tint)
    }
}

func formatMilliseconds(_ value: Double?) -> String {
    guard let value else { return "—" }
    return value < 10 ? String(format: "%.1f ms", value) : String(format: "%.0f ms", value)
}

private func countryName(_ code: String) -> String {
    let flag = code.uppercased().unicodeScalars.compactMap { UnicodeScalar(127_397 + $0.value) }.map(String.init).joined()
    let name = AppLocale.selected.locale.localizedString(forRegionCode: code) ?? code
    return "\(flag) \(name)"
}

// MARK: - Internet

private struct InternetCard: View {
    @Bindable private var model = ConnectionViewModel.shared

    var body: some View {
        ConnectionCard(title: "Internet") {
            let status = model.status
            if !status.lookupEnabled {
                Text("Looking up the public address is off. Turn it on in Settings › Network to see it here.")
                    .foregroundStyle(Theme.muted)
                    .padding(.vertical, 9)
            } else if status.refreshedAt != nil, status.publicIPv4 == nil, status.publicIPv6 == nil, !status.isRefreshing {
                Label("Couldn't reach Cloudflare or OpenDNS to find the public address.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.warning)
                    .padding(.vertical, 9)
            }
            if status.lookupEnabled {
                ConnectionRow("Public IPv4", status.publicIPv4?.ip, copy: true, monospaced: true)
                ConnectionRow("Public IPv6", status.publicIPv6?.ip ?? (status.refreshedAt == nil ? nil : AppLocale.string("None found")),
                              copy: status.publicIPv6 != nil, monospaced: true)
                let address = status.publicIPv4 ?? status.publicIPv6
                ConnectionRow("Provider", address.flatMap(providerText))
                if let country = address?.country {
                    ConnectionRow("Country", countryName(country))
                }
                if let colo = address?.colo {
                    ConnectionRow(label: "Cloudflare edge") {
                        HStack(spacing: 6) {
                            Text(verbatim: colo)
                            if address?.warp == true { ConnectionTag(text: "WARP", tint: Theme.accent) }
                        }
                    }
                }
                if let name = address?.reverseName { ConnectionRow("Reverse DNS", name, copy: true) }
                if let since = currentSince { ConnectionRow(label: "Since") { Text(since, format: .dateTime.day().month().hour().minute()) } }
            }
            ConnectionRow(label: "NAT") { natView }
        }
    }

    private func providerText(_ address: PublicAddress) -> String? {
        guard let holder = address.holder else { return nil }
        return address.asn.map { "\(holder) (AS\($0))" } ?? holder
    }

    /// When the current IPv4 (or IPv6) address was first seen.
    private var currentSince: Date? {
        guard let ip = model.primaryPublicIP else { return nil }
        return model.history.first { $0.ip == ip }?.firstSeenAt
    }

    @ViewBuilder
    private var natView: some View {
        let hop = model.status.providerHop?.description ?? ""
        switch model.status.natLayout {
        case .single:
            Text("One NAT: the router has a public address")
        case .double:
            VStack(alignment: .leading, spacing: 2) {
                Label("Double NAT: another router is in front of yours", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warning)
                Text("The hop after your router is \(hop), a private address. Port forwarding must be set on both.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .carrierGrade:
            VStack(alignment: .leading, spacing: 2) {
                Label("Carrier-grade NAT: the provider shares one address", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warning)
                Text("The hop after your router is \(hop). Connections from the internet can't reach this network; ask the provider for a public IP.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .unknown:
            Text(model.status.local.vpnCarriesAllTraffic ? "Unknown while all traffic goes through a VPN" : "Unknown: the hops past the router didn't answer")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - This Mac

private struct ThisMacCard: View {
    @Bindable private var model = ConnectionViewModel.shared

    var body: some View {
        ConnectionCard(title: "This Mac") {
            if let primary = model.status.local.primary {
                ConnectionRow("Interface", [primary.serviceName, primary.name].compactMap { $0 }.joined(separator: " · "))
                ConnectionRow("IPv4", primary.ipv4.map { "\($0)/\(primary.ipv4Prefix ?? 32)" }, copy: true, monospaced: true)
                ConnectionRow("Subnet mask", primary.subnetMask?.description, monospaced: true)
                ConnectionRow("Router", primary.router, copy: true, monospaced: true)
                ipv6Rows(primary)
                ConnectionRow(label: "MAC address") {
                    HStack(spacing: 6) {
                        Text(verbatim: primary.mac?.description ?? "—").font(.body.monospaced())
                        if primary.mac?.isLocallyAdministered == true {
                            ConnectionTag(text: "Private", systemImage: "lock.shield")
                                .help("A private Wi-Fi address: this Mac shows this network a made-up hardware address")
                        }
                    }
                }
                ConnectionRow("MTU", primary.mtu.map { "\($0)" })
                if model.status.path?.kind != .wifi, let speed = primary.linkSpeedBitsPerSecond {
                    ConnectionRow("Link speed", formatBitRate(Double(speed)))
                }
                if let dhcp = primary.dhcp { dhcpRows(dhcp) }
            } else {
                Text("No network interface is connected.").foregroundStyle(Theme.muted).padding(.vertical, 9)
            }
            if !model.status.local.others.isEmpty {
                ForEach(model.status.local.others, id: \.name) { other in
                    ConnectionRow(LocalizedStringKey(other.serviceName ?? other.name),
                                  other.ipv4.map { "\($0)/\(other.ipv4Prefix ?? 32)" }, copy: true, monospaced: true)
                }
            }
        }
    }

    @ViewBuilder
    private func ipv6Rows(_ primary: InterfaceDetails) -> some View {
        let global = primary.ipv6.filter { $0.kind != .linkLocal }
        if global.isEmpty {
            ConnectionRow("IPv6", primary.ipv6.isEmpty ? nil : AppLocale.string("Link-local only"))
        }
        ForEach(global, id: \.address) { entry in
            ConnectionRow(label: entry.kind == .temporary ? "IPv6 (temporary)" : "IPv6", copyText: entry.address) {
                Text(verbatim: "\(entry.address)/\(entry.prefixLength)").font(.body.monospacedDigit())
            }
        }
        if let router = primary.ipv6Router, !global.isEmpty { ConnectionRow("IPv6 router", router, monospaced: true) }
    }

    @ViewBuilder
    private func dhcpRows(_ dhcp: DHCPLeaseInfo) -> some View {
        ConnectionRow("DHCP server", dhcp.server, monospaced: true)
        if let end = dhcp.leaseEnd {
            ConnectionRow(label: "Lease") {
                if let start = dhcp.leaseStart {
                    Text("\(start, format: .dateTime.day().month().hour().minute()) – \(end, format: .dateTime.day().month().hour().minute())")
                } else {
                    Text("Until \(end, format: .dateTime.day().month().hour().minute())")
                }
            }
        }
        if let domain = dhcp.domainName { ConnectionRow("Domain", domain) }
    }
}

// MARK: - Wi-Fi

private struct WiFiCard: View {
    @Bindable private var model = ConnectionViewModel.shared

    var body: some View {
        ConnectionCard(title: "Wi-Fi") {
            if let wifi = model.wifi {
                ConnectionRow(label: "Network") { networkName(wifi) }
                if let bssid = wifi.bssid { ConnectionRow("Access point", bssid, copy: true, monospaced: true) }
                ConnectionRow(label: "Signal") {
                    HStack(spacing: 6) {
                        Text(verbatim: "\(wifi.rssi) dBm · \(AppLocale.string("noise")) \(wifi.noise) dBm · SNR \(wifi.snr) dB")
                            .monospacedDigit()
                        qualityTag(wifi.quality)
                    }
                }
                ConnectionRow("Channel", channelText(wifi))
                ConnectionRow("Standard", [wifi.generation, wifi.standard.map { "(\($0))" }].compactMap { $0 }.joined(separator: " "))
                ConnectionRow("Transmit rate", String(format: "%.0f Mbps", wifi.transmitRateMbps))
                ConnectionRow(label: "Security") {
                    if let security = wifi.security, security == "Open" || security == "WEP" {
                        Label(security == "Open" ? AppLocale.string("Open (not encrypted)") : security, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.warning)
                    } else {
                        Text(verbatim: wifi.security ?? "—")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func networkName(_ wifi: WiFiStatus) -> some View {
        if let ssid = wifi.ssid {
            Text(verbatim: ssid)
        } else {
            switch model.wifiNameAccess.state {
            case .granted:
                Text("—").foregroundStyle(.secondary)
            case .notAsked:
                Button("Show Network Name…") { model.wifiNameAccess.request() }
                    .help("macOS shows the Wi-Fi network's name only to apps with Location access")
            case .denied:
                HStack(spacing: 6) {
                    Text("Needs Location access").foregroundStyle(.secondary)
                    Button("Open Settings…") { model.wifiNameAccess.request() }
                }
            }
        }
    }

    private func channelText(_ wifi: WiFiStatus) -> String {
        let band: String? = switch wifi.band {
        case .ghz2: "2.4 GHz"
        case .ghz5: "5 GHz"
        case .ghz6: "6 GHz"
        case nil: nil
        }
        let details = [band, wifi.channelWidthMHz.map { "\($0) MHz" }].compactMap { $0 }.joined(separator: ", ")
        guard let channel = wifi.channel else { return details }
        return details.isEmpty ? "\(channel)" : "\(channel) (\(details))"
    }

    private func qualityTag(_ quality: WiFiStatus.Quality) -> some View {
        switch quality {
        case .excellent: ConnectionTag(text: "Excellent", tint: Theme.good)
        case .good: ConnectionTag(text: "Good", tint: Theme.good)
        case .fair: ConnectionTag(text: "Fair", tint: Theme.warning)
        case .poor: ConnectionTag(text: "Poor", tint: Theme.bad)
        }
    }
}

// MARK: - DNS

private struct DNSCard: View {
    @Bindable private var model = ConnectionViewModel.shared

    var body: some View {
        ConnectionCard(title: "DNS") {
            let dns = model.status.local.dns
            ConnectionRow(label: "Servers") {
                VStack(alignment: .leading, spacing: 2) {
                    if dns.servers.isEmpty { Text("—").foregroundStyle(.secondary) }
                    ForEach(dns.servers, id: \.self) { server in
                        HStack(spacing: 6) {
                            Text(verbatim: server).font(.body.monospacedDigit())
                            if let timing = model.status.dnsTimings.first(where: { $0.server == server }) {
                                Text(verbatim: formatMilliseconds(timing.milliseconds)).font(.caption).foregroundStyle(.secondary)
                                    .help(timing.milliseconds == nil ? "Didn't answer a lookup sent straight to it" : "Time to answer a lookup sent straight to it")
                            }
                        }
                    }
                }
            }
            ConnectionRow(label: "Set by") {
                switch dns.source {
                case .manual: Text("Typed in System Settings")
                case .vpn: Text("The VPN")
                case .network: Text("The network (DHCP)")
                }
            }
            if !dns.offeredByNetwork.isEmpty {
                ConnectionRow("Network offers", dns.offeredByNetwork.joined(separator: ", "), monospaced: true)
            }
            if !dns.searchDomains.isEmpty { ConnectionRow("Search domains", dns.searchDomains.joined(separator: ", ")) }
            ForEach(dns.scoped, id: \.domains) { scoped in
                ConnectionRow(label: "Split DNS") {
                    Text(verbatim: "\(scoped.domains.joined(separator: ", ")) → \(scoped.servers.joined(separator: ", "))")
                }
            }
            if let egress = model.status.dnsEgress {
                ConnectionRow(label: "Leaves through") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: [egress.ip, egress.holder].compactMap { $0 }.joined(separator: " · "))
                        Text("The resolver that finally asks the internet for you")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - VPN and proxy

private struct VPNProxyCard: View {
    @Bindable private var model = ConnectionViewModel.shared

    var body: some View {
        ConnectionCard(title: "VPN & Proxy") {
            let local = model.status.local
            if local.tunnels.isEmpty {
                ConnectionRow("VPN", AppLocale.string("Not in use"))
            } else {
                ForEach(local.tunnels, id: \.name) { tunnel in
                    ConnectionRow(label: "VPN") {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: tunnelName(tunnel))
                            Text(verbatim: tunnel.addresses.joined(separator: ", ")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                ConnectionRow(label: "Traffic") {
                    Text(local.vpnCarriesAllTraffic ? "Everything goes through the VPN" : "Only some networks go through the VPN")
                }
            }
            let proxies = local.proxies
            if !proxies.isActive {
                ConnectionRow("Proxy", AppLocale.string("Not in use"))
            } else {
                if let http = proxies.http { ConnectionRow("HTTP proxy", http, copy: true) }
                if let https = proxies.https { ConnectionRow("HTTPS proxy", https, copy: true) }
                if let socks = proxies.socks { ConnectionRow("SOCKS proxy", socks, copy: true) }
                if let pac = proxies.autoConfigURL { ConnectionRow("Auto-config (PAC)", pac, copy: true) }
                if proxies.autoDiscovery { ConnectionRow("Auto-discovery", AppLocale.string("On")) }
                if !proxies.exceptions.isEmpty { ConnectionRow("Bypassed for", proxies.exceptions.joined(separator: ", ")) }
            }
        }
    }

    private func tunnelName(_ tunnel: VPNTunnel) -> String {
        let name = tunnel.serviceName ?? (tunnel.looksLikeTailscale ? "Tailscale" : nil)
        return [name, tunnel.name].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Quality

private struct QualityCard: View {
    @Bindable private var model = ConnectionViewModel.shared
    @State private var latencySelection: Date?
    @State private var throughputSelection: Date?

    var body: some View {
        ConnectionCard(title: "Latency to the Internet", note: "last hour", isRows: false) {
            // Before the first ping there is no loss to report, not 0%.
            if model.latency.isEmpty {
                figures.redacted(reason: .placeholder).skeleton()
            } else {
                figures
            }
            if model.latency.count >= 2 {
                latencyChart
            }
            Text("Measured once a minute, and every few seconds while this page is open. The figures are for the last 10 minutes.")
                .font(.caption)
                .foregroundStyle(Theme.muted)
        }
        if model.throughput.count >= 2 {
            ConnectionCard(title: "Traffic on \(model.status.local.primary?.name ?? "")", note: "last 10 minutes", isRows: false) {
                throughputChart
            }
        }
    }

    private var figures: some View {
        HStack(alignment: .top, spacing: 12) {
            stats("Internet", subtitle: "1.1.1.1", model.internetStats, color: ConnectionChartColor.first)
            stats("Router", subtitle: model.status.local.primary?.router, model.gatewayStats, color: ConnectionChartColor.second)
            stats("Provider", subtitle: model.status.providerHop?.description, model.providerStats, color: ConnectionChartColor.third)
        }
    }

    private func stats(_ title: LocalizedStringKey, subtitle: String?, _ stats: ConnectionViewModel.LatencyStats, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
                Text(title).font(.subheadline.weight(.semibold))
                if let subtitle { Text(verbatim: subtitle).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            }
            Text(verbatim: stats.count == 0 ? "00 ms" : formatMilliseconds(stats.average)).font(.title3.weight(.semibold).monospacedDigit())
            Text("Jitter \(formatMilliseconds(stats.jitter)) · Loss \(stats.lossPercent, format: .number.precision(.fractionLength(0)))%")
                .font(.caption)
                .foregroundStyle(stats.lossPercent >= 5 ? Theme.warning : .secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var seriesScale: KeyValuePairs<String, Color> {
        [AppLocale.string("Internet"): ConnectionChartColor.first,
         AppLocale.string("Router"): ConnectionChartColor.second,
         AppLocale.string("Provider"): ConnectionChartColor.third]
    }

    /// Apart from the chart, with every type written out: older compilers
    /// ran out of time on the whole expression.
    @ChartContentBuilder
    private func latencyMarks(at date: Date, value: Double, name: String, line: String, isMain: Bool) -> some ChartContent {
        if isMain {
            AreaMark(x: .value("Time", date), y: .value("ms", value), series: .value("Target", line), stacking: .unstacked)
                .foregroundStyle(ConnectionChartColor.first.opacity(0.16))
        }
        LineMark(x: .value("Time", date), y: .value("ms", value), series: .value("Target", line))
            .foregroundStyle(by: .value("Target", name))
            .lineStyle(StrokeStyle(lineWidth: isMain ? 2 : 1.5))
    }

    /// The internet's line over its own area; the router and the provider
    /// under it as thinner lines, to see which of them a peak comes from.
    private var latencyChart: some View {
        let internet = AppLocale.string("Internet")
        let series: [(String, KeyPath<ConnectionViewModel.LatencySample, Double?>)] = [
            (internet, \.internet), (AppLocale.string("Router"), \.gateway), (AppLocale.string("Provider"), \.provider),
        ]
        let selected = latencySelection.flatMap { date in model.latency.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) } }
        let end = model.latency.last?.date ?? Date()
        return VStack(alignment: .leading, spacing: 4) {
            Chart {
                ForEach(series, id: \.0) { name, keyPath in
                    ForEach(Array(ConnectionViewModel.segments(model.latency, keyPath).enumerated()), id: \.offset) { index, segment in
                        let line = "\(name) \(index)"
                        ForEach(segment) { sample in
                            latencyMarks(at: sample.date, value: sample[keyPath: keyPath] ?? 0, name: name, line: line, isMain: name == internet)
                        }
                    }
                }
                if let selected {
                    RuleMark(x: .value("Time", selected.date))
                        .foregroundStyle(.secondary.opacity(0.5))
                        .annotation(position: .top, overflowResolution: .init(x: .fit, y: .disabled)) {
                            tooltip(selected.date, rows: series.map { ($0.0, formatMilliseconds(selected[keyPath: $0.1])) })
                        }
                }
            }
            .chartForegroundStyleScale(seriesScale)
            .chartXScale(domain: end.addingTimeInterval(-ConnectionViewModel.latencyWindow)...end)
            .chartXSelection(value: $latencySelection)
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine().foregroundStyle(Theme.line)
                    AxisValueLabel { if let ms = value.as(Double.self) { Text(verbatim: "\(Int(ms)) ms") } }
                }
            }
            .frame(height: 160)
        }
    }

    private var throughputChart: some View {
        let inName = AppLocale.string("Download")
        let outName = AppLocale.string("Upload")
        let selected = throughputSelection.flatMap { date in
            model.throughput.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
        }
        return VStack(alignment: .leading, spacing: 4) {
            Chart {
                ForEach(model.throughput) { sample in
                    LineMark(x: .value("Time", sample.date), y: .value("bps", sample.inBitsPerSecond), series: .value("Direction", inName))
                        .foregroundStyle(by: .value("Direction", inName))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                    LineMark(x: .value("Time", sample.date), y: .value("bps", sample.outBitsPerSecond), series: .value("Direction", outName))
                        .foregroundStyle(by: .value("Direction", outName))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                if let selected {
                    RuleMark(x: .value("Time", selected.date))
                        .foregroundStyle(.secondary.opacity(0.5))
                        .annotation(position: .top, overflowResolution: .init(x: .fit, y: .disabled)) {
                            tooltip(selected.date, rows: [(inName, formatBitRate(selected.inBitsPerSecond)),
                                                          (outName, formatBitRate(selected.outBitsPerSecond))])
                        }
                }
            }
            .chartForegroundStyleScale([inName: ConnectionChartColor.first, outName: ConnectionChartColor.second])
            .chartXSelection(value: $throughputSelection)
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine().foregroundStyle(Theme.line)
                    AxisValueLabel { if let bps = value.as(Double.self) { Text(verbatim: formatBitRate(bps)) } }
                }
            }
            .frame(height: 140)
        }
    }

    private func tooltip(_ date: Date, rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(date, format: .dateTime.hour().minute().second()).font(.caption2).foregroundStyle(.secondary)
            ForEach(rows, id: \.0) { name, value in
                HStack(spacing: 6) {
                    Text(verbatim: name).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(verbatim: value).monospacedDigit()
                }
                .font(.caption)
            }
        }
        .padding(6)
        .frame(minWidth: 130)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - History

private struct PublicIPHistoryCard: View {
    @Bindable private var model = ConnectionViewModel.shared
    @State private var isConfirmingClear = false

    var body: some View {
        ConnectionCard(title: "Public IP History", isRows: false) {
            if model.history.isEmpty {
                Text(model.status.lookupEnabled ? "No addresses recorded yet." : "Nothing is recorded while the public address lookup is off.")
                    .foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("Address"); Text("Provider"); Text("First seen"); Text("Last seen")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    ForEach(model.history.prefix(30)) { record in
                        GridRow {
                            Text(verbatim: record.ip).font(.body.monospacedDigit()).textSelection(.enabled)
                            Text(verbatim: record.holder ?? "—").lineLimit(1)
                            Text(record.firstSeenAt, format: .dateTime.day().month().year().hour().minute())
                            Text(record.lastSeenAt, format: .dateTime.day().month().year().hour().minute())
                        }
                    }
                }
                HStack {
                    Text("A new address is recorded when it changes; a notification can be turned on in Settings › Network.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear History…", role: .destructive) { isConfirmingClear = true }
                }
            }
        }
        .confirmationDialog("Clear the public IP history?", isPresented: $isConfirmingClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { model.clearHistory() }
        }
    }
}
