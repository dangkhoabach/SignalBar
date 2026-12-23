import SignalBarCore
import SwiftUI

/// The detail page's sections, picked from the segmented control in the
/// toolbar.
private enum DetailTab: String, CaseIterable, Identifiable {
    case stats, services, nginx, logs, firewall, activityLog
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .stats: "Stats"
        case .services: "Services"
        case .nginx: "Nginx"
        case .logs: "Logs"
        case .firewall: "Firewall"
        case .activityLog: "Activity"
        }
    }
}

struct RemoteServerDetailView: View {
    let serverId: Int64

    @State private var viewModel = RemoteServerDetailViewModel(
        repo: AppDatabase.shared.map { RemoteServerRepository(dbQueue: $0.dbQueue) }
    )
    @State private var selectedTab: DetailTab = .stats
    @State private var firewall = FirewallViewModel()
    @State private var isEditingServer = false
    @State private var logFilter = ""
    @State private var width: CGFloat = 1000

    /// Below this the segmented control would go into the toolbar's » menu,
    /// so the tabs become a pop-up menu that always shows the current one.
    private static let segmentsWidth: CGFloat = 740

    var body: some View {
        Group {
            if let server = viewModel.server {
                VStack(spacing: 0) {
                    ServerDetailHeader(server: server, osName: viewModel.osInfo?.prettyName) {
                        isEditingServer = true
                    }
                    Divider()
                    // `minHeight: 0`: a tab whose own minimum is taller than the
                    // smallest window would push the whole window's content up.
                    tabContent(server)
                        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .pageTitle(verbatim: server.name)
                // `.principal` gets the segmented control the native toolbar
                // pill (Liquid Glass on macOS 26+), like the app's other
                // toolbar-hosted controls.
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        if width < Self.segmentsWidth {
                            tabPicker.pickerStyle(.menu)
                        } else {
                            tabPicker.pickerStyle(.segmented)
                        }
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        tabActions
                    }
                }
                .sheet(isPresented: $isEditingServer) {
                    RemoteServerFormView(
                        mode: .edit(server),
                        onUpdate: { updated, newCredential, sudoPassword in
                            RemoteServerListViewModel.shared.updateServer(updated, newCredential: newCredential, sudoPassword: sudoPassword)
                            viewModel.load(serverId: serverId)
                        }
                    )
                    .environment(\.locale, AppLocale.selected.locale)
                }
            } else if viewModel.isMissing {
                ContentUnavailableView("Server not found", systemImage: "questionmark.circle", description: Text("It was deleted."))
            } else {
                // Something to appear, or `onAppear` below never runs.
                Color.clear
            }
        }
        .onAppear {
            viewModel.load(serverId: serverId)
            if let server = viewModel.server { firewall.show(server) }
            fetchOnFirstVisit(to: selectedTab)
        }
        .onChange(of: viewModel.server) { _, server in
            if let server { firewall.show(server) }
        }
        .onChange(of: selectedTab) { _, newTab in
            // Each tab reads on the first visit instead of waiting for a
            // click on Refresh; later visits keep what was read.
            fetchOnFirstVisit(to: newTab)
        }
        .alert("Error", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("OK") { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .confirmationDialog(
            viewModel.pendingAction?.confirmationMessage ?? "",
            isPresented: Binding(
                get: { viewModel.pendingAction != nil },
                set: { if !$0 { viewModel.pendingAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Confirm", role: .destructive) { viewModel.confirmPendingAction() }
            Button("Cancel", role: .cancel) { viewModel.pendingAction = nil }
        }
    }

    private var tabPicker: some View {
        Picker("Section", selection: $selectedTab) {
            ForEach(DetailTab.allCases) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    @ViewBuilder
    private func tabContent(_ server: RemoteServer) -> some View {
        switch selectedTab {
        case .stats: statsTab
        case .services: servicesTab
        case .nginx: nginxTab
        case .logs: logsTab
        case .firewall: FirewallTabView(viewModel: firewall)
        case .activityLog: activityLogTab
        }
    }

    /// The current tab's own actions, in the toolbar where every tab puts
    /// them. The Firewall tab adds its own.
    @ViewBuilder
    private var tabActions: some View {
        switch selectedTab {
        case .stats:
            refreshButton(isRunning: viewModel.isRunning(RemoteServerDetailViewModel.statsKey), help: "Read CPU, memory, disk and uptime again") {
                viewModel.refreshStats()
            }
        case .services:
            refreshButton(isRunning: viewModel.runningKeys.contains { $0.hasPrefix("status:") }, help: "Check every service again") {
                viewModel.refreshAllStatuses()
            }
            .disabled(viewModel.allowlistedServices.isEmpty)
        case .logs:
            refreshButton(isRunning: viewModel.selectedLogPath.map { viewModel.isRunning(RemoteAction.tailLog(path: $0, lines: viewModel.logLineCount).logName) } ?? false,
                          help: "Read the last lines again") {
                viewModel.refreshLog()
            }
            .disabled(viewModel.selectedLogPath == nil)
        case .firewall:
            FirewallToolbarActions(viewModel: firewall)
        case .nginx, .activityLog:
            EmptyView()
        }
    }

    private func refreshButton(isRunning: Bool, help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if isRunning {
                ProgressView().controlSize(.small)
            } else {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
        .help(help)
        .disabled(isRunning)
    }

    private func fetchOnFirstVisit(to tab: DetailTab) {
        switch tab {
        case .stats:
            guard viewModel.diskUsage == nil, viewModel.memoryUsage == nil, viewModel.uptime == nil else { return }
            viewModel.refreshStats()
        case .services:
            guard viewModel.serviceStatuses.isEmpty else { return }
            viewModel.refreshAllStatuses()
        case .nginx, .logs, .firewall, .activityLog:
            break
        }
    }

    // MARK: - Services tab

    private var servicesTab: some View {
        List {
            Section {
                ForEach(viewModel.allowlistedServices) { entry in
                    serviceRow(entry)
                }
            } header: {
                Text("systemd services SignalBar may start, stop and restart on this server")
            }
        }
        .listStyle(.inset)
        .overlay {
            if viewModel.allowlistedServices.isEmpty {
                ServerEmptyState(
                    title: "No Services",
                    systemImage: "gearshape.2",
                    description: "Add a systemd service below, such as nginx, to see whether it runs and to start, stop or restart it."
                ) { EmptyView() }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            addBar(
                placeholder: "nginx",
                label: "Service name",
                text: $viewModel.newServiceName,
                add: viewModel.addServiceToAllowlist
            )
        }
    }

    private func serviceRow(_ entry: RemoteAllowlistEntry) -> some View {
        let name = entry.value
        let state = viewModel.serviceStatuses[name]
        let isChecking = viewModel.isRunning("status:\(name)")
        return HStack(spacing: 10) {
            Image(systemName: "gearshape")
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text(verbatim: name).font(.body.monospaced())
            if isChecking, state == nil {
                SkeletonBlock(width: 72, height: 17).skeleton()
            } else {
                serviceStatePill(state)
                if isChecking { ProgressView().controlSize(.small) }
            }
            Spacer()
            switch state {
            case "active":
                Button("Restart") { viewModel.pendingAction = .serviceRestart(name: name) }
                Button("Stop") { viewModel.pendingAction = .serviceStop(name: name) }
            case nil:
                Button("Check") { viewModel.refreshStatus(name) }
                    .disabled(isChecking)
            default:
                Button("Start") { viewModel.pendingAction = .serviceStart(name: name) }
            }
            Button {
                viewModel.removeServiceFromAllowlist(entry)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Remove from this list (the service itself is untouched)")
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button("Check Status") { viewModel.refreshStatus(name) }
            Divider()
            Button("Start") { viewModel.pendingAction = .serviceStart(name: name) }
            Button("Restart") { viewModel.pendingAction = .serviceRestart(name: name) }
            Button("Stop") { viewModel.pendingAction = .serviceStop(name: name) }
            Divider()
            Button("Remove from List", role: .destructive) { viewModel.removeServiceFromAllowlist(entry) }
        }
    }

    @ViewBuilder
    private func serviceStatePill(_ state: String?) -> some View {
        switch state {
        case "active": StatusPill("Running", systemImage: "circle.fill", tone: .good)
        case "inactive": StatusPill("Stopped", systemImage: "stop.circle", tone: .neutral)
        case "failed": StatusPill("Failed", systemImage: "exclamationmark.triangle.fill", tone: .bad)
        case "activating", "reloading", "deactivating": StatusPill(verbatim: state ?? "", systemImage: "hourglass", tone: .warning)
        case nil: StatusPill("Not checked", tone: .neutral)
        case let other?: StatusPill(verbatim: other, tone: .neutral)
        }
    }

    /// A text field and an Add button pinned under a list.
    private func addBar(placeholder: String, label: LocalizedStringKey, text: Binding<String>, add: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                TextField(label, text: text, prompt: Text(verbatim: placeholder))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit(add)
                Button("Add", systemImage: "plus", action: add)
                    .disabled(text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(10)
        }
        .background(.bar)
    }

    // MARK: - Nginx tab

    private var nginxTab: some View {
        HSplitView {
            pathList(
                title: "Config files",
                entries: viewModel.allowlistedConfigPaths,
                selection: viewModel.openConfigPath,
                select: { viewModel.openConfig($0) },
                remove: { viewModel.removeConfigPathFromAllowlist($0) },
                newPath: $viewModel.newConfigPath,
                placeholder: "/etc/nginx/sites-available/default",
                add: viewModel.addConfigPathToAllowlist
            )
            configEditor
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The allowlisted paths of the Nginx and Logs tabs: a native selection
    /// list, with the field that adds a path under it.
    private func pathList(
        title: LocalizedStringKey,
        entries: [RemoteAllowlistEntry],
        selection: String?,
        select: @escaping (String) -> Void,
        remove: @escaping (RemoteAllowlistEntry) -> Void,
        newPath: Binding<String>,
        placeholder: String,
        add: @escaping () -> Void
    ) -> some View {
        List(selection: Binding(get: { selection }, set: { if let path = $0, path != selection { select(path) } })) {
            Section(title) {
                ForEach(entries) { entry in
                    Label {
                        Text(verbatim: entry.value)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.head)
                    } icon: {
                        Image(systemName: "doc.text")
                    }
                    .help(entry.value)
                    .tag(entry.value)
                    .contextMenu {
                        Button("Remove from List", role: .destructive) { remove(entry) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if entries.isEmpty {
                Text("No paths yet. Add one below.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            addBar(placeholder: placeholder, label: "Path", text: newPath, add: add)
        }
        .frame(minWidth: 220, idealWidth: 260, maxWidth: 360)
    }

    /// The open file and its controls in one row, or in two when the path
    /// would squeeze the controls.
    private func fileBar(_ path: String, isEdited: Bool = false, @ViewBuilder controls: () -> some View) -> some View {
        let name = HStack(spacing: 8) {
            Text(verbatim: path).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            if isEdited { StatusPill("Edited", systemImage: "pencil", tone: .warning) }
        }
        let buttons = HStack(spacing: 8) { controls() }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                name
                Spacer()
                buttons
            }
            VStack(alignment: .leading, spacing: 8) {
                name
                buttons
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var configEditor: some View {
        if let path = viewModel.openConfigPath {
            VStack(alignment: .leading, spacing: 0) {
                fileBar(path, isEdited: viewModel.hasUnsavedConfig) {
                    // Left to right in the order they are used.
                    Button("Save", systemImage: "square.and.arrow.down") { viewModel.saveConfig() }
                        .disabled(viewModel.isLoadingConfig || !viewModel.hasUnsavedConfig || viewModel.isRunning("writeFile(\(path))"))
                        .keyboardShortcut("s", modifiers: .command)
                    Button("Test", systemImage: "checkmark.seal") { viewModel.runNginxTest() }
                        .disabled(viewModel.hasUnsavedConfig || viewModel.isRunning(RemoteAction.nginxTest.logName))
                        .help(viewModel.hasUnsavedConfig ? "Save first: nginx tests the file on the server" : "Check the saved configuration with nginx -t")
                    Button("Reload", systemImage: "arrow.clockwise") { viewModel.requestReload() }
                        .mainButton()
                        .disabled(viewModel.nginxTestPassed != true || viewModel.hasUnsavedConfig)
                        .help(viewModel.nginxTestPassed == true ? "Apply this configuration now" : "Run Test successfully first")
                }
                Text("Save, then Test, then Reload: nginx reloads only a configuration that passed its test.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                Divider()

                if viewModel.isLoadingConfig {
                    textSkeleton
                } else {
                    TextEditor(text: $viewModel.configEditorText)
                        .font(.system(.body, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(4)
                }

                if let output = viewModel.nginxTestOutput {
                    Divider()
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: viewModel.nginxTestPassed == true ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(viewModel.nginxTestPassed == true ? Theme.good : Theme.bad)
                        Text(output)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background((viewModel.nginxTestPassed == true ? Theme.good : Theme.bad).opacity(0.06))
                }
            }
        } else {
            ServerEmptyState(
                title: "Select a Config File",
                systemImage: "doc.text",
                description: "Pick a file on the left to view and edit it."
            ) { EmptyView() }
        }
    }

    // MARK: - Logs tab

    private var logsTab: some View {
        HSplitView {
            pathList(
                title: "Log files",
                entries: viewModel.allowlistedLogPaths,
                selection: viewModel.selectedLogPath,
                select: { viewModel.selectLogPath($0) },
                remove: { viewModel.removeLogPathFromAllowlist($0) },
                newPath: $viewModel.newLogPath,
                placeholder: "/var/log/nginx/error.log",
                add: viewModel.addLogPathToAllowlist
            )
            logViewer
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var log: String { viewModel.logOutput ?? "" }

    private var filteredLog: String {
        let filter = logFilter.trimmingCharacters(in: .whitespaces)
        guard !filter.isEmpty else { return log }
        return log.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(filter) }
            .joined(separator: "\n")
    }

    @ViewBuilder
    private var logViewer: some View {
        if let path = viewModel.selectedLogPath {
            VStack(alignment: .leading, spacing: 0) {
                fileBar(path) {
                    TextField("Filter", text: $logFilter, prompt: Text("Show lines containing…"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .frame(minWidth: 80, idealWidth: 200, maxWidth: 200)
                    Picker("Lines", selection: $viewModel.logLineCount) {
                        Text(verbatim: "50").tag(50)
                        Text(verbatim: "100").tag(100)
                        Text(verbatim: "500").tag(500)
                    }
                    .pickerStyle(.segmented)
                    .tint(Theme.accentFill)
                    .fixedSize()
                    .help("How many of the last lines to read")
                    .onChange(of: viewModel.logLineCount) { _, _ in viewModel.refreshLog() }
                }
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(log.isEmpty ? AppLocale.string("No output yet.") : filteredLog)
                            .opacity(viewModel.isReadingLog ? 0 : 1)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                        Color.clear.frame(height: 1).id("end")
                    }
                    // A log is read from its end: show the newest lines.
                    .onChange(of: viewModel.logOutput) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                    .overlay { if viewModel.isReadingLog { textSkeleton } }
                }
            }
        } else {
            ServerEmptyState(
                title: "Select a Log File",
                systemImage: "doc.plaintext",
                description: "Pick a file on the left to read its last lines."
            ) { EmptyView() }
        }
    }

    // MARK: - Stats tab

    /// Card layout ported from `SystemView`'s own cards (`GroupBox` +
    /// `Label` header + trailing value + `StatBar`) so the local-machine and
    /// remote-server stats pages read as the same design language.
    private var statsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("A snapshot from the last refresh. Refresh in the toolbar reads it again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let error = viewModel.statsErrorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.bad)
                }

                if statsLoaded {
                    statsGrid
                } else if viewModel.isRunning(RemoteServerDetailViewModel.statsKey) {
                    statsGrid.redacted(reason: .placeholder)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Loading")
                } else {
                    ServerEmptyState(
                        title: "No Stats Yet",
                        systemImage: "gauge",
                        description: "Read CPU, disk, memory and uptime from the server."
                    ) {
                        Button("Read Now") { viewModel.refreshStats() }
                    }
                }
            }
            .padding()
        }
    }

    private var statsLoaded: Bool {
        viewModel.diskUsage != nil || viewModel.memoryUsage != nil || viewModel.uptime != nil || viewModel.cpuUsage != nil
    }

    /// In place of a reading: a dash when the server didn't give it, and
    /// while the first one runs, text as long as the reading will be.
    private func missing(_ sample: String) -> String { statsLoaded ? "—" : sample }

    private var statsGrid: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                cpuStatCard
                diskStatCard
            }
            HStack(alignment: .top, spacing: 12) {
                memoryStatCard
                loadAverageStatCard
            }
            HStack(alignment: .top, spacing: 12) {
                uptimeStatCard
                Color.clear
            }
        }
    }

    private var diskPercent: Double {
        guard let disk = viewModel.diskUsage else { return 0 }
        return Double(disk.usePercent.trimmingCharacters(in: CharacterSet(charactersIn: "%"))) ?? 0
    }

    private var memoryPercent: Double {
        guard let mem = viewModel.memoryUsage, mem.totalMB > 0 else { return 0 }
        return Double(mem.usedMB) / Double(mem.totalMB) * 100
    }

    private var swapPercent: Double {
        guard let mem = viewModel.memoryUsage, let total = mem.swapTotalMB, let used = mem.swapUsedMB, total > 0 else { return 0 }
        return Double(used) / Double(total) * 100
    }

    private var cpuStatCard: some View {
        statCard(title: "CPU", systemImage: "cpu", trailingText: viewModel.cpuUsage.map { "\(Int($0.busyPercent.rounded()))%" }) {
            StatBar(percent: viewModel.cpuUsage?.busyPercent ?? 0, color: statBarColor(viewModel.cpuUsage?.busyPercent ?? 0))
            // I/O wait is idle time, so it stays out of the bar — but a high
            // figure with a low load average is a stuck kernel counter, and
            // hiding it would hide the one clue that says so.
            if let ioWait = viewModel.cpuUsage?.ioWaitPercent, ioWait >= 1 {
                Text("I/O wait \(Int(ioWait.rounded()))%")
                    .font(.caption)
                    .foregroundStyle(ioWait >= 50 ? Theme.warning : .secondary)
            }
        }
    }

    private var diskStatCard: some View {
        statCard(title: "Disk (/)", systemImage: "internaldrive", trailingText: viewModel.diskUsage?.usePercent) {
            StatBar(percent: diskPercent, color: statBarColor(diskPercent))
            Text(viewModel.diskUsage.map { "\($0.used) used of \($0.size)" } ?? missing("00G used of 000G"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var memoryStatCard: some View {
        statCard(title: "Memory", systemImage: "memorychip", trailingText: viewModel.memoryUsage.map { _ in "\(Int(memoryPercent.rounded()))%" }) {
            StatBar(percent: memoryPercent, color: statBarColor(memoryPercent))
            Text(viewModel.memoryUsage.map { "\($0.usedMB) MB used of \($0.totalMB) MB" } ?? missing("0000 MB used of 0000 MB"))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let mem = viewModel.memoryUsage, let swapTotal = mem.swapTotalMB, swapTotal > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Swap").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(mem.swapUsedMB ?? 0) MB / \(swapTotal) MB").font(.caption).foregroundStyle(.secondary)
                    }
                    StatBar(percent: swapPercent, color: statBarColor(swapPercent))
                }
            }
        }
    }

    private var loadAverageStatCard: some View {
        statCard(title: "Load Average", systemImage: "gauge.with.dots.needle.50percent", trailingText: nil) {
            if let uptime = viewModel.uptime, !uptime.loadAverages.isEmpty {
                Text(uptime.loadAverages.map { String(format: "%.2f", $0) }.joined(separator: "  ·  "))
                    .font(.title3.monospacedDigit())
                Text("1, 5 and 15 minutes").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(missing("0.00  ·  0.00  ·  0.00")).font(.title3.monospacedDigit()).foregroundStyle(.secondary)
                if !statsLoaded { Text("1, 5 and 15 minutes").font(.caption) }
            }
        }
    }

    private var uptimeStatCard: some View {
        statCard(title: "Uptime", systemImage: "clock", trailingText: nil) {
            Text(viewModel.uptime?.raw ?? missing("00:00:00 up 00 days, 00:00, 0 users, load average: 0.00, 0.00, 0.00"))
                .font(.title3.monospacedDigit())
                .lineLimit(2)
        }
    }

    private func statBarColor(_ percent: Double) -> Color {
        if percent >= 90 { return Theme.bad }
        if percent >= 70 { return Theme.warning }
        return Theme.accent
    }

    @ViewBuilder
    private func statCard<Content: View>(
        title: LocalizedStringKey,
        systemImage: String,
        trailingText: String?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label {
                        Text(title).font(.subheadline.weight(.medium))
                    } icon: {
                        Image(systemName: systemImage)
                    }
                    .foregroundStyle(.secondary)
                    Spacer()
                    if let trailingText {
                        Text(trailingText).font(.subheadline.weight(.semibold))
                    }
                }
                content()
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Activity log tab

    private var activityLogTab: some View {
        List {
            Section {
                ForEach(viewModel.commandLog) { entry in
                    activityLogRow(entry)
                        .listRowSeparator(.hidden)
                        .padding(.vertical, 4)
                }
            } header: {
                Text("Everything SignalBar ran on this server, newest first")
            }
        }
        .listStyle(.inset)
        .overlay {
            if viewModel.commandLog.isEmpty {
                ServerEmptyState(
                    title: "No Activity Yet",
                    systemImage: "clock",
                    description: "Every action SignalBar runs on this server is listed here."
                ) { EmptyView() }
            }
        }
    }

    /// Card-style row (icon + status + excerpt in its own shaded block) so
    /// the pass/fail signal stands out when several entries in a row failed.
    private func activityLogRow(_ entry: RemoteCommandLogEntry) -> some View {
        let succeeded = entry.exitCode == 0
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(succeeded ? Theme.good : Theme.bad)
                .font(.title3)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(entry.action)
                        .font(.body.monospaced().weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(entry.executedAt, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(AppLocale.date(entry.executedAt, .abbreviated, time: .standard))
                }
                if let excerpt = entry.outputExcerpt, !excerpt.isEmpty {
                    Text(excerpt)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    /// The lines of a config file or a log on their way, where the text
    /// starts: neither has line numbers.
    private var textSkeleton: some View {
        SkeletonCode(lines: 30, gutter: 0).padding(.leading, -14).clipped()
    }
}

/// Thin horizontal progress bar — copy of `SystemView`'s private `StatBar`.
private struct StatBar: View {
    let percent: Double
    let color: Color
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(color)
                    .frame(width: geo.size.width * CGFloat(min(max(percent, 0), 100)) / 100)
            }
        }
        .frame(height: height)
    }
}
