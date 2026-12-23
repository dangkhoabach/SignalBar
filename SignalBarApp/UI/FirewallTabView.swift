import AppKit
import SignalBarCore
import SwiftUI

/// The Firewall tab of `RemoteServerDetailView`: a server's UFW rules and
/// fail2ban bans, read and changed over SSH through `FirewallViewModel`.
struct FirewallTabView: View {
    @Bindable var viewModel: FirewallViewModel

    var body: some View {
        if let server = viewModel.server {
            if server.firewallAccess == .off {
                FirewallSetupView(server: server, viewModel: viewModel)
            } else {
                content(server)
            }
        }
    }

    private func content(_ server: RemoteServer) -> some View {
        VStack(spacing: 0) {
            notices(server)
            if let snapshot = viewModel.snapshot, snapshot.probe.hasUFW {
                statusTiles(snapshot)
                controlBar(server, snapshot: snapshot)
                Divider()
            }
            main(server)
        }
        .task(id: server.id) {
            if viewModel.snapshot == nil, viewModel.loadError == nil { viewModel.refresh() }
        }
        .sheet(item: $viewModel.editor) { editor in
            FirewallRuleFormView(viewModel: viewModel, editing: { if case .edit(let row) = editor { row } else { nil } }())
                .environment(\.locale, AppLocale.selected.locale)
        }
        .sheet(item: $viewModel.pendingToggle) { toggle in
            FirewallToggleSheet(viewModel: viewModel, serverName: server.name, enable: toggle.enable)
                .environment(\.locale, AppLocale.selected.locale)
        }
        .confirmationDialog(
            "Delete this rule?",
            isPresented: Binding(get: { viewModel.pendingDelete != nil }, set: { if !$0 { viewModel.pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: viewModel.pendingDelete
        ) { row in
            // Only offered when the change passes the checks; otherwise the
            // message says why.
            if let spec = FirewallRuleSpec(row.rule), case .success? = viewModel.preview(.delete(spec, number: row.number)) {
                Button("Delete", role: .destructive) { viewModel.delete(row) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text(verbatim: confirmationText(for: FirewallRuleSpec(row.rule).map { .delete($0, number: row.number) }))
        }
        .confirmationDialog(
            "Unban this address?",
            isPresented: Binding(get: { viewModel.pendingUnban != nil }, set: { if !$0 { viewModel.pendingUnban = nil } }),
            titleVisibility: .visible,
            presenting: viewModel.pendingUnban
        ) { address in
            Button("Unban") { viewModel.unban(address) }
            Button("Cancel", role: .cancel) {}
        } message: { address in
            Text(verbatim: confirmationText(for: .unban(address)))
        }
    }

    /// The command that will run, and what it does to SSH from this Mac.
    private func confirmationText(for change: FirewallChange?) -> String {
        guard let change, let result = viewModel.preview(change) else { return "" }
        switch result {
        case .success(let preview):
            var lines = preview.change.commands.map { "sudo " + FirewallViewModel.shortUFW($0) }
            if preview.needsSafetyNet {
                lines.append("")
                lines.append(FirewallLabels.safetyNetNote(hasSystemdRun: viewModel.snapshot?.probe.hasSystemdRun == true))
            }
            return lines.joined(separator: "\n")
        case .failure(let error):
            return FirewallViewModel.message(for: error)
        }
    }

    // MARK: - Status

    /// Four answers at a glance: is the firewall on, does SSH from this Mac
    /// still get in, what happens to traffic no rule mentions, and how much
    /// there is below.
    private func statusTiles(_ snapshot: FirewallSnapshot) -> some View {
        let probe = snapshot.probe
        let reachability = snapshot.reachability
        let banned = snapshot.bans?.reduce(0) { $0 + $1.addresses.count }
        return HStack(alignment: .top, spacing: 10) {
            ServerSummaryTile(
                title: "Firewall",
                systemImage: probe.enabled ? "checkmark.shield" : "shield.slash",
                value: Text(probe.enabled ? "Active" : "Inactive"),
                tone: probe.enabled ? .good : .warning
            ) {
                if viewModel.canManage {
                    Button(probe.enabled ? "Turn Off…" : "Turn On…") {
                        viewModel.pendingToggle = .init(enable: !probe.enabled)
                    }
                    .controlSize(.small)
                    .disabled(viewModel.isBusy)
                } else {
                    Text(probe.enabled ? "Rules below are enforced" : "Every port is reachable")
                }
            }
            ServerSummaryTile(
                title: "SSH from This Mac",
                systemImage: "lock.laptopcomputer",
                value: Text(sshVerdictTitle(reachability.verdict)),
                tone: sshVerdictTone(reachability.verdict)
            ) {
                sshVerdictFooter(snapshot, reachability: reachability)
            }
            ServerSummaryTile(
                title: "Incoming by Default",
                systemImage: "arrow.down.to.line",
                value: Text(verbatim: FirewallLabels.policy(probe.defaultIncoming).localizedCapitalized),
                tone: probe.defaultIncoming == "ACCEPT" ? .warning : .neutral
            ) {
                Text("Outgoing: \(FirewallLabels.policy(probe.defaultOutgoing)) · IPv6 \(probe.ipv6 ? AppLocale.string("on") : AppLocale.string("off"))")
            }
            ServerSummaryTile(
                title: "Rules",
                systemImage: "list.bullet.rectangle",
                value: Text(verbatim: "\(viewModel.rows.count)")
            ) {
                if let banned {
                    Text("Banned by fail2ban: \(banned)")
                } else {
                    Text("Read \(snapshot.readAt, format: .relative(presentation: .named))")
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private func sshVerdictTitle(_ verdict: FirewallVerdict) -> LocalizedStringKey {
        switch verdict {
        case .allowed: "Gets In"
        case .blocked: "Blocked"
        case .unknown: "Unknown"
        }
    }

    private func sshVerdictTone(_ verdict: FirewallVerdict) -> StatusPill.Tone {
        switch verdict {
        case .allowed: .good
        case .blocked: .bad
        case .unknown: .warning
        }
    }

    @ViewBuilder
    private func sshVerdictFooter(_ snapshot: FirewallSnapshot, reachability: FirewallReachability.Result) -> some View {
        if !snapshot.probe.enabled, reachability.verdict == .allowed {
            Text("Nothing is filtered while the firewall is off")
        } else if let number = viewModel.sshRowNumber {
            Text("Through rule \(number), marked Your SSH")
        } else if reachability.verdict == .unknown {
            Text("The server didn't say where this Mac connects from")
        } else if let address = viewModel.myAddress {
            Text("From \(address), by the default policy")
        } else {
            Text("By the default policy")
        }
    }

    /// Rules or bans, the search, and the tab's settings, in one row under
    /// the tiles. Adding a rule and reading again sit in the toolbar.
    /// The time of the last read goes first when there is no room for all.
    private func controlBar(_ server: RemoteServer, snapshot: FirewallSnapshot) -> some View {
        ViewThatFits(in: .horizontal) {
            controls(server, snapshot: snapshot, showsReadTime: true)
            controls(server, snapshot: snapshot, showsReadTime: false)
        }
        .padding(.horizontal)
        .padding(.bottom, 10)
    }

    private func controls(_ server: RemoteServer, snapshot: FirewallSnapshot, showsReadTime: Bool) -> some View {
        HStack(spacing: 10) {
            if let bans = snapshot.bans {
                Picker("Show", selection: $viewModel.section) {
                    Text("Rules").tag(FirewallViewModel.Section.rules)
                    Text("Banned (\(bans.reduce(0) { $0 + $1.addresses.count }))")
                        .tag(FirewallViewModel.Section.banned)
                }
                .pickerStyle(.segmented)
                .tint(Theme.accentFill)
                .labelsHidden()
                .fixedSize()
            } else {
                Text("Rules").font(.headline)
            }
            if viewModel.section == .rules || snapshot.bans == nil {
                NativeSearchField(text: $viewModel.searchText, placeholder: AppLocale.string("Search port, IP, comment"))
                    .frame(minWidth: 100, idealWidth: 200, maxWidth: 260)
            }
            Spacer(minLength: 8)
            if showsReadTime {
                Text("Read \(snapshot.readAt, format: .relative(presentation: .named))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            settingsMenu(server)
        }
    }

    private func settingsMenu(_ server: RemoteServer) -> some View {
        Menu {
            Picker("Access", selection: Binding(
                get: { server.firewallAccess },
                set: { viewModel.setAccess($0, watch: server.firewallWatch) }
            )) {
                Text("View Only").tag(FirewallAccess.read)
                Text("View and Change").tag(FirewallAccess.manage)
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Alert on Changes Made Elsewhere", isOn: Binding(
                get: { server.firewallWatch },
                set: { viewModel.setAccess(server.firewallAccess, watch: $0) }
            ))
            Button("Copy sudoers Line for Reading") { copy(FirewallCommand.sudoersReadLine(user: server.username)) }
            Divider()
            Button("Turn Off the Firewall Tab") { viewModel.setAccess(.off, watch: false) }
        } label: {
            Label(server.firewallAccess == .manage ? "View and Change" : "View Only", systemImage: "slider.horizontal.3")
        }
        .fixedSize()
        .help("Who may change the rules here, alerts, and sudo")
    }

    // MARK: - Notices

    @ViewBuilder
    private func notices(_ server: RemoteServer) -> some View {
        let snapshot = viewModel.snapshot
        VStack(spacing: 0) {
            if let applying = viewModel.applying {
                FirewallNotice(style: .progress) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: applying).font(.callout.monospaced())
                        if viewModel.applyingWithSafetyNet {
                            Text("Checking that a new SSH connection still gets in. If it doesn't, the previous rules are put back within 2 minutes.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let banner = viewModel.banner {
                FirewallNotice(style: FirewallNotice.Style(banner.style)) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: banner.text).textSelection(.enabled)
                        Spacer()
                        if let undo = banner.undo, viewModel.canManage {
                            Button("Undo") { viewModel.undo(undo) }.disabled(viewModel.isBusy)
                        }
                        Button { viewModel.banner = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless)
                            .help("Dismiss")
                    }
                }
            }
            if let error = viewModel.loadError, snapshot != nil {
                FirewallNotice(style: .failure) { Text(verbatim: error).textSelection(.enabled) }
            }
            if !viewModel.addedOutside.isEmpty || !viewModel.removedOutside.isEmpty {
                FirewallNotice(style: .warning) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("The rules changed outside SignalBar since you last looked: \(viewModel.addedOutside.count) added, \(viewModel.removedOutside.count) removed.")
                            if !viewModel.addedOutside.isEmpty {
                                Text("New rules are marked in the list.").font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(Array(viewModel.removedOutside.enumerated()), id: \.offset) { _, rule in
                                Text("Removed: \(FirewallLabels.summary(rule))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Dismiss") { viewModel.dismissOutsideChanges() }
                    }
                }
            }
            if let snapshot, snapshot.probe.hasUFW {
                if snapshot.probe.hasDocker {
                    FirewallNotice(style: .info) {
                        Text("Docker is installed: ports it publishes bypass these rules.")
                    }
                }
                if snapshot.skippedLines > 0 {
                    FirewallNotice(style: .info) {
                        Text("Lines of the rule files that couldn't be read and aren't shown: \(snapshot.skippedLines).")
                    }
                }
                if !viewModel.canManage { viewOnlyNotice }
            }
        }
    }

    private var viewOnlyNotice: some View {
        FirewallNotice(style: .info) {
            Text("View only. Choose View and Change in the menu next to the search to edit the rules.")
        }
    }

    // MARK: - Main area

    @ViewBuilder
    private func main(_ server: RemoteServer) -> some View {
        if let snapshot = viewModel.snapshot {
            if !snapshot.probe.hasUFW {
                ContentUnavailableView {
                    Label("UFW Isn't Installed", systemImage: "shield.slash")
                } description: {
                    if snapshot.probe.hasFirewalld {
                        Text("This server uses firewalld, which SignalBar doesn't manage yet.")
                    } else {
                        Text("SignalBar manages UFW, and this server doesn't have it.")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.section == .banned, let bans = snapshot.bans {
                bansList(bans, error: snapshot.bansError)
            } else {
                rulesTable
            }
        } else if let error = viewModel.loadError {
            ContentUnavailableView {
                Label("Couldn't Read the Firewall", systemImage: "exclamationmark.shield")
            } description: {
                Text(verbatim: error)
            } actions: {
                Button("Try Again") { viewModel.refresh() }
                if server.sudoMode == .passwordless {
                    Button("Copy sudoers Line for Reading") { copy(FirewallCommand.sudoersReadLine(user: server.username)) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            skeleton
        }
    }

    /// The tab while the first read runs: the tiles, the row of controls and
    /// the table, each where it will be.
    private var skeleton: some View {
        VStack(spacing: 0) {
            if !viewModel.canManage { viewOnlyNotice.skeleton() }
            HStack(alignment: .top, spacing: 10) {
                ForEach(0..<4) { index in
                    ServerSummaryTile(title: "Incoming by Default", systemImage: "shield", value: Text("Active")) {
                        if index == 0, viewModel.canManage {
                            Button("Turn Off…") {}.controlSize(.small)
                        } else {
                            Text("Rules below are enforced")
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal)
            .padding(.top, 12)
            .padding(.bottom, 8)
            HStack(spacing: 10) {
                SkeletonBlock(width: 140, height: 22)
                SkeletonBlock(width: 200, height: 22)
                Spacer(minLength: 8)
                SkeletonBlock(width: 130, height: 22)
            }
            .skeleton()
            .padding(.horizontal)
            .padding(.bottom, 10)
            Divider()
            // An overlay: the rows are cut to the room there is.
            Color.clear
                .overlay(alignment: .top) {
                    VStack(spacing: 0) {
                        skeletonRow(-1).frame(height: 32).padding(.bottom, 4)
                        ForEach(0..<12) { skeletonRow($0).frame(height: 24) }
                    }
                }
                .clipped()
                .skeleton()
        }
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }

    /// The columns' own ideal widths, shared out as the table does.
    private static let columnWidths: [CGFloat] = [44, 230, 80, 170, 160, 90, 56]

    /// One row of the table's columns; -1 is their titles.
    private func skeletonRow(_ row: Int) -> some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ForEach(Self.columnWidths.indices, id: \.self) { column in
                    let width: CGFloat = proxy.size.width * Self.columnWidths[column] / 830
                    let text: CGFloat = row < 0 ? 0.35 : SkeletonBlock.fraction(row + column) * 0.75
                    // The last column holds the row's buttons.
                    SkeletonBlock(width: column == 6 ? 0 : width * text, height: row < 0 ? 8 : 10)
                        .frame(width: width, height: proxy.size.height, alignment: .leading)
                }
            }
        }
        .padding(.horizontal)
    }

    private var rulesTable: some View {
        Table(viewModel.filteredRows, selection: $viewModel.selection) {
            TableColumn("#") { row in
                Text(verbatim: row.numbers.map(String.init).joined(separator: ", ")).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 28, ideal: 44, max: 72)
            TableColumn("To") { row in
                HStack(spacing: 6) {
                    if !row.rule.isEditable {
                        Image(systemName: "lock").font(.caption).foregroundStyle(.secondary)
                            .help("SignalBar shows this rule but can't edit it: change it on the server")
                    }
                    Text(verbatim: FirewallLabels.destination(row.rule)).font(.body.monospaced()).lineLimit(1)
                    if row.number == viewModel.sshRowNumber {
                        FirewallTag(text: "Your SSH", color: Theme.accent)
                            .help("This rule lets SignalBar's SSH connection in")
                    }
                    if viewModel.addedOutside.contains(row.rule) {
                        FirewallTag(text: "New", color: Theme.warning)
                            .help("Added outside SignalBar since you last looked")
                    }
                }
            }
            .width(min: 140, ideal: 230)
            TableColumn("Action") { row in
                FirewallActionBadge(rule: row.rule)
            }
            .width(min: 60, ideal: 80)
            TableColumn("From") { row in
                HStack(spacing: 6) {
                    Text(verbatim: FirewallLabels.source(row.rule)).font(.body.monospaced()).lineLimit(1)
                    if viewModel.usesPreviousAddress(row) {
                        FirewallTag(text: "Old IP", color: Theme.warning)
                            .help("An address this Mac had before. Right-click to let the current one in instead.")
                    } else if !row.rule.sourceIsAny, FirewallViewModel.canonical(row.rule.source) == viewModel.myAddress.map(FirewallViewModel.canonical) {
                        FirewallTag(text: "This Mac", color: Theme.accent)
                    }
                }
            }
            .width(min: 110, ideal: 170)
            TableColumn("Comment") { row in
                Text(verbatim: row.rule.comment).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 160)
            TableColumn("Family") { row in
                Text(verbatim: FirewallLabels.families(row)).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 50, ideal: 90)
            TableColumn("") { row in
                rowActions(row)
            }
            .width(56)
        }
        // The selected row is filled with it, under white text.
        .tint(Theme.accentFill)
        .contextMenu(forSelectionType: Int.self) { ids in
            if ids.count == 1, let id = ids.first, let row = viewModel.row(number: id) {
                if viewModel.canManage, row.rule.isEditable {
                    Button("Edit…") { viewModel.editor = .edit(row) }
                    if viewModel.usesPreviousAddress(row), let address = viewModel.myAddress {
                        Button("Let In \(address) Instead") { viewModel.replacePreviousAddress(in: row) }
                    }
                    Button("Delete…", role: .destructive) { viewModel.pendingDelete = row }
                    Divider()
                }
                if let command = viewModel.ufwCommand(for: row) {
                    Button("Copy ufw Command") { copy(command) }
                }
            }
        } primaryAction: { ids in
            if viewModel.canManage, !viewModel.isBusy, let id = ids.first, let row = viewModel.row(number: id), row.rule.isEditable {
                viewModel.editor = .edit(row)
            }
        }
        .overlay {
            if viewModel.filteredRows.isEmpty {
                if viewModel.searchText.isEmpty {
                    ContentUnavailableView("No Rules", systemImage: "shield",
                                           description: Text("Only the default policy applies."))
                } else {
                    ContentUnavailableView.search(text: viewModel.searchText)
                }
            }
        }
    }

    /// Edit and delete on the row itself, not only in the context menu.
    @ViewBuilder
    private func rowActions(_ row: FirewallRuleRow) -> some View {
        if viewModel.canManage, row.rule.isEditable {
            HStack(spacing: 8) {
                Button {
                    viewModel.editor = .edit(row)
                } label: {
                    Label("Edit…", systemImage: "pencil")
                }
                .help("Edit this rule")
                Button(role: .destructive) {
                    viewModel.pendingDelete = row
                } label: {
                    Label("Delete…", systemImage: "trash")
                }
                .help("Delete this rule")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            // Follows the row: white on a selected one.
            .foregroundStyle(.secondary)
            .disabled(viewModel.isBusy)
        }
    }

    private func bansList(_ bans: [FirewallBan], error: String?) -> some View {
        List {
            if let error {
                Text(verbatim: error).font(.caption.monospaced()).foregroundStyle(Theme.bad).textSelection(.enabled)
            }
            ForEach(bans, id: \.jail) { ban in
                Section {
                    if ban.addresses.isEmpty {
                        Text("Nothing banned").foregroundStyle(.secondary)
                    }
                    ForEach(ban.addresses, id: \.self) { address in
                        HStack {
                            Text(verbatim: address).font(.body.monospaced()).textSelection(.enabled)
                            if let tag = addressTag(address) {
                                FirewallTag(text: tag, color: Theme.warning)
                            }
                            Spacer()
                            if viewModel.canManage {
                                Button("Unban…") { viewModel.pendingUnban = address }
                                    .disabled(viewModel.isBusy)
                            }
                        }
                    }
                } header: {
                    Text(verbatim: "\(ban.jail) (\(ban.addresses.count))")
                }
            }
        }
        .listStyle(.inset)
        .overlay {
            if bans.allSatisfy(\.addresses.isEmpty), error == nil {
                ContentUnavailableView("No Banned Addresses", systemImage: "checkmark.shield")
            }
        }
    }

    private func addressTag(_ address: String) -> LocalizedStringKey? {
        let canonical = FirewallViewModel.canonical(address)
        if canonical == viewModel.myAddress.map(FirewallViewModel.canonical)
            || viewModel.currentPublicAddresses.map(FirewallViewModel.canonical).contains(canonical) {
            return "This Mac"
        }
        if viewModel.previousAddresses.contains(canonical) { return "Old IP" }
        return nil
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Toolbar

/// The Firewall tab's toolbar items: add a rule, read everything again.
struct FirewallToolbarActions: View {
    let viewModel: FirewallViewModel

    var body: some View {
        if let snapshot = viewModel.snapshot, snapshot.probe.hasUFW, viewModel.canManage {
            Button {
                viewModel.section = .rules
                viewModel.editor = .add
            } label: {
                Label("Add Rule", systemImage: "plus")
            }
            .help("Open a port or block an address")
            .disabled(viewModel.isBusy)
        }
        if viewModel.server?.firewallAccess ?? .off != .off {
            Button {
                viewModel.refresh()
            } label: {
                if viewModel.isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .help("Read the rules and bans again")
            .disabled(viewModel.isBusy)
        }
    }
}

// MARK: - Setup

/// What the tab shows until it's turned on for the server.
private struct FirewallSetupView: View {
    let server: RemoteServer
    let viewModel: FirewallViewModel

    @State private var access: FirewallAccess = .read
    @State private var watch = false

    var body: some View {
        Form {
            Section {
                Label("Firewall: UFW and fail2ban", systemImage: "shield.lefthalf.filled")
                    .font(.headline)
                Text("See this server's UFW rules and fail2ban bans, and change them without typing commands. SignalBar checks every change against the rules first, and won't make one that shuts this Mac out of SSH.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker("Access", selection: $access) {
                    Text("View only").tag(FirewallAccess.read)
                    Text("View and change").tag(FirewallAccess.manage)
                }
                .pickerStyle(.radioGroup)
                Toggle("Alert when the firewall is turned off or its rules change outside SignalBar", isOn: $watch)
                Text("The check runs every 5 minutes and doesn't need sudo.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                switch server.sudoMode {
                case .passwordless:
                    Text("Reading the rules runs sudo without a password. If the server asks for one, store the sudo password in the server's settings, or allow these commands in sudoers.")
                case .password:
                    Text("SignalBar sends the sudo password stored for this server when sudo asks for it.")
                }
            } header: {
                Text("sudo")
            }
            Section {
                HStack {
                    Spacer()
                    Button("Turn On") { viewModel.setAccess(access, watch: watch) }
                    .mainButton()
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Turning the firewall on or off

/// Asks for the server's name before ufw is turned on or off: both change
/// what reaches the whole server at once.
private struct FirewallToggleSheet: View {
    let viewModel: FirewallViewModel
    let serverName: String
    let enable: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var typedName = ""

    var body: some View {
        let result = viewModel.preview(.setEnabled(enable))
        VStack(alignment: .leading, spacing: 14) {
            Label(enable ? "Turn on the firewall?" : "Turn off the firewall?",
                  systemImage: enable ? "shield.lefthalf.filled" : "shield.slash")
                .font(.headline)
            if enable {
                Text("Incoming connections that no rule allows are refused from then on.")
            } else {
                Text("Every port on the server becomes reachable, whatever the rules say.")
            }
            switch result {
            case .failure(let error):
                Text(verbatim: FirewallViewModel.message(for: error)).foregroundStyle(Theme.bad)
            case .success(let preview):
                if preview.needsSafetyNet {
                    Text(verbatim: FirewallLabels.safetyNetNote(hasSystemdRun: viewModel.snapshot?.probe.hasSystemdRun == true))
                        .font(.callout).foregroundStyle(.secondary)
                }
            case nil:
                EmptyView()
            }
            Text("Type the server's name, \(serverName), to confirm.")
                .font(.callout)
            TextField("Server name", text: $typedName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(enable ? "Turn On" : "Turn Off", role: enable ? nil : .destructive) {
                    viewModel.apply(.setEnabled(enable))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .tint(Theme.accentFill)
                .disabled(typedName.trimmingCharacters(in: .whitespaces) != serverName || (try? result?.get()) == nil)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: - Pieces

enum FirewallLabels {
    /// What a rule lets in or keeps out on this server: `22/tcp`, `80,443`,
    /// an app profile, or any port.
    static func destination(_ rule: FirewallRule) -> String {
        var text: String
        if let app = rule.destinationApp {
            text = app
        } else if rule.destinationPort == "any" {
            text = rule.proto == "any" ? AppLocale.string("Any port") : AppLocale.string("Any port") + "/" + rule.proto
        } else {
            text = rule.proto == "any" ? rule.destinationPort : rule.destinationPort + "/" + rule.proto
        }
        if !rule.destinationIsAny { text = rule.destination + " " + text }
        if let interface = rule.interfaceIn { text += " (in " + interface + ")" }
        if let interface = rule.interfaceOut { text += " (out " + interface + ")" }
        return text
    }

    static func source(_ rule: FirewallRule) -> String {
        var text = rule.sourceIsAny ? AppLocale.string("Anywhere") : rule.source
        if let app = rule.sourceApp { text += " (" + app + ")" }
        if rule.sourcePort != "any" { text += " port " + rule.sourcePort }
        return text
    }

    static func families(_ row: FirewallRuleRow) -> String {
        row.families.map { $0 == .ipv4 ? "IPv4" : "IPv6" }.joined(separator: " + ")
    }

    static func summary(_ rule: FirewallRule) -> String {
        "\(rule.action.rawValue) \(destination(rule)) ← \(source(rule))"
    }

    /// `DROP` → Deny, the way `ufw status verbose` words it.
    static func policy(_ value: String) -> String {
        switch value.uppercased() {
        case "DROP": AppLocale.string("deny")
        case "REJECT": AppLocale.string("reject")
        case "ACCEPT": AppLocale.string("allow")
        default: value.lowercased()
        }
    }

    static func safetyNetNote(hasSystemdRun: Bool) -> String {
        hasSystemdRun
            ? AppLocale.string("This can affect SSH from this Mac. SignalBar checks that a new connection still gets in afterwards; if it doesn't, the server puts the previous rules back within 2 minutes.")
            : AppLocale.string("This can affect SSH from this Mac, and the server has no systemd-run for an automatic restore. SignalBar still undoes the change if the rules it reads back would block it.")
    }
}

struct FirewallActionBadge: View {
    let rule: FirewallRule

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(color.opacity(0.15), in: Capsule())
                .foregroundStyle(color)
            if rule.direction == "out" {
                Text("out").font(.caption).foregroundStyle(.secondary)
            }
            if rule.forward {
                Text("route").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var label: LocalizedStringKey {
        switch rule.action {
        case .allow: "Allow"
        case .deny: "Deny"
        case .reject: "Reject"
        case .limit: "Limit"
        }
    }

    private var color: Color {
        switch rule.action {
        case .allow: Theme.good
        case .deny: Theme.bad
        case .reject: Theme.warning
        case .limit: Theme.accent
        }
    }
}

struct FirewallTag: View {
    let text: LocalizedStringKey
    let color: Color

    var body: some View {
        Text(text)
            .fixedSize()
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

/// One line above the rules: progress, a result, or something to know.
private struct FirewallNotice<Content: View>: View {
    enum Style {
        case progress, info, success, warning, failure

        init(_ style: FirewallViewModel.Banner.Style) {
            switch style {
            case .success: self = .success
            case .warning: self = .warning
            case .failure: self = .failure
            }
        }
    }

    let style: Style
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            icon
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(tint.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder
    private var icon: some View {
        switch style {
        case .progress: ProgressView().controlSize(.small)
        case .info: Image(systemName: "info.circle").foregroundStyle(.secondary)
        case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.good)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
        case .failure: Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.bad)
        }
    }

    private var tint: Color {
        switch style {
        case .progress, .info: .secondary
        case .success: Theme.good
        case .warning: Theme.warning
        case .failure: Theme.bad
        }
    }
}
