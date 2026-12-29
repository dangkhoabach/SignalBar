import SignalBarCore
import SwiftUI

/// The menu bar panel, laid out as in the author's other menu bar apps: a
/// header with the domains summary, the domains that are down, and a footer
/// with the app-level actions.
struct MenuBarPanelView: View {
    static let width: CGFloat = 360
    /// Past this many, the rest of the domains that are down are counted, not listed.
    static let listedLimit = 8

    @AppStorage("languagePreference") private var languageRaw = AppLocale.systemDefault.rawValue

    var body: some View {
        // The panel is not part of a SwiftUI scene, so the in-app language is
        // applied here rather than inherited.
        MenuBarPanelContent()
            .environment(\.locale, (AppLocale(rawValue: languageRaw) ?? .systemDefault).locale)
            .frame(width: Self.width)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                StatusBarController.shared.fitPanel(height: height)
            }
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct MenuBarPanelContent: View {
    @Bindable private var model = MenuBarStatusViewModel.shared
    @Bindable private var connection = ConnectionViewModel.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            VStack(spacing: 12) {
                domains
                ForEach(model.downTargets.prefix(MenuBarPanelView.listedLimit)) { overview in
                    DownTargetRow(overview: overview, outage: model.outages[overview.id])
                }
                if model.downTargets.count > MenuBarPanelView.listedLimit {
                    Text("And \(model.downTargets.count - MenuBarPanelView.listedLimit) more")
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                }
                network
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            Rectangle().fill(Theme.line).frame(height: 1)
            footer
        }
        .fixedSize(horizontal: false, vertical: true)
        .tint(Theme.accent)
    }

    private var header: some View {
        HStack {
            Text(verbatim: "SignalBar").font(.system(size: 16, weight: .bold))
            Spacer()
            if !model.downTargets.isEmpty {
                StatusPill("\(model.downTargets.count) down", systemImage: "exclamationmark.triangle", tone: .bad)
            } else if model.isMacOffline {
                StatusPill("No network", systemImage: "wifi.slash", tone: .neutral)
            } else if model.summary.unchecked > 0 {
                StatusPill("Not checked yet", systemImage: "clock", tone: .neutral)
            } else if model.summary.monitored > 0 {
                StatusPill("All up", systemImage: "checkmark", tone: .good)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 15)
        .padding(.bottom, 12)
    }

    private var domains: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.hasTargets {
                HStack(alignment: .firstTextBaseline) {
                    Group {
                        if model.summary.monitored == 0 {
                            Text("None watched")
                        } else if model.isMacOffline {
                            Text("This Mac is offline")
                        } else {
                            Text("\(model.summary.up) of \(model.summary.monitored) up")
                        }
                    }
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    Spacer()
                    Text("last 24 h").font(.system(size: 11.5)).foregroundStyle(Theme.muted)
                }
                // Keeps its place while the day is read, so the panel opens
                // at its full height.
                Group {
                    if let day = model.day {
                        CheckBars(timeline: day, showsReadout: false)
                    } else {
                        Color.clear
                    }
                }
                .frame(height: 34)
                if model.isMacOffline {
                    Text("Domains are checked again as soon as this Mac has a network.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Label("No domains yet.", systemImage: "waveform.path.ecg").foregroundStyle(Theme.muted)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .help(model.domainsLabel)
    }

    @ViewBuilder
    private var network: some View {
        let ip = model.showsPublicIP ? connection.primaryPublicIP : nil
        if model.network != nil || ip != nil {
            VStack(spacing: 0) {
                if let summary = model.network { NetworkPanelRow(summary: summary) }
                if model.network != nil, ip != nil { Rectangle().fill(Theme.line).frame(height: 1) }
                if let ip {
                    PublicIPPanelRow(ip: ip, holder: (connection.status.publicIPv4 ?? connection.status.publicIPv6)?.holder,
                                     latency: connection.latency.last?.internet)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .cardSurface()
        }
    }

    private var footer: some View {
        HStack(spacing: 2) {
            footerButton("Show SignalBar", systemImage: "macwindow") { WindowPresenter.showMainWindow() }
            footerButton("Settings…", systemImage: "gearshape") { WindowPresenter.showSettings() }
            footerButton("Check for Updates…", systemImage: "arrow.triangle.2.circlepath") { AppUpdater.checkForUpdates() }
            Spacer()
            footerButton("Quit SignalBar", systemImage: "power") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func footerButton(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.text2)
        .help(title)
        .accessibilityLabel(title)
    }
}

/// One line for the Network feature: devices online, and what needs a look.
/// Opens the Devices page.
private struct NetworkPanelRow: View {
    let summary: NetworkRepository.Summary
    @State private var isHovered = false

    var body: some View {
        Button {
            StatusBarController.shared.closePanel()
            AppNavigationState.shared.sidebarSelection = .networkDevices
            WindowPresenter.showMainWindow()
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "laptopcomputer.and.iphone").foregroundStyle(Theme.accent).frame(width: 18)
                Text("\(summary.online) of \(summary.devices) devices online").fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 0)
                if summary.conflictsRecently > 0 {
                    Label { Text(summary.conflictsRecently, format: .number) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .foregroundStyle(Theme.warning)
                        .help("IP conflicts today")
                }
                if summary.watchedOffline > 0 {
                    Label { Text(summary.watchedOffline, format: .number) } icon: { Image(systemName: "eye.slash") }
                        .foregroundStyle(Theme.bad)
                        .help("Watched devices offline")
                }
                if summary.newRecently > 0 {
                    StatusPill("\(summary.newRecently) new", tone: .accent)
                }
            }
            .panelRow(isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// The public IP; clicking copies it.
private struct PublicIPPanelRow: View {
    let ip: String
    let holder: String?
    /// The last round trip to the internet.
    let latency: Double?
    @State private var isHovered = false
    @State private var copied = false

    var body: some View {
        Button {
            ConnectionViewModel.copy(ip)
            copied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                copied = false
            }
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "globe").foregroundStyle(Theme.accent).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: ip).fontWeight(.medium).monospacedDigit().lineLimit(1).truncationMode(.middle)
                    if !details.isEmpty {
                        Text(verbatim: details).font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if copied {
                    Text("Copied").font(.callout).foregroundStyle(Theme.muted)
                } else {
                    Image(systemName: "doc.on.doc").foregroundStyle(Theme.muted)
                }
            }
            .panelRow(isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Copy the public IP")
        .accessibilityLabel(Text("Public IP") + Text(verbatim: " \(ip)"))
        .accessibilityHint("Copy the public IP")
    }

    private var details: String {
        [holder, latency.map { formatMilliseconds($0) }].compactMap { $0 }.joined(separator: " · ")
    }
}

private extension View {
    func panelRow(isHovered: Bool) -> some View {
        padding(.horizontal, 13)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
            .background(isHovered ? Color.primary.opacity(0.06) : .clear)
    }
}

/// A domain that is down: its name and address, opening its page in the
/// main window.
private struct DownTargetRow: View {
    let overview: TargetOverview
    let outage: Outage?
    @State private var isHovered = false
    @Environment(\.locale) private var locale

    var body: some View {
        Button {
            StatusBarController.shared.closePanel()
            AppNavigationState.shared.handleNotificationRoute("/targets/\(overview.id)")
            WindowPresenter.showMainWindow()
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.bad)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: overview.target.name).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                    detail.font(.system(size: 12)).foregroundStyle(Theme.text2).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
            .background(isHovered ? Color.primary.opacity(0.06) : .clear, in: shape)
            .background(Theme.badSoft, in: shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    private var detail: Text {
        let error = overview.latestCheck?.errorMessage.map(CheckFailure.describe) ?? overview.target.url
        guard let outage, let duration = DomainSummary.duration(since: outage.since, width: .abbreviated, locale: locale) else {
            return Text(verbatim: error)
        }
        return Text("Down \(duration)") + Text(verbatim: " · \(error)")
    }
}
