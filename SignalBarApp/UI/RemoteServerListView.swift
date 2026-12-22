import SignalBarCore
import SwiftUI

struct RemoteServerListView: View {
    @Bindable private var viewModel = RemoteServerListViewModel.shared
    @Bindable private var navigationState = AppNavigationState.shared
    @State private var navigationPath = NavigationPath()
    @State private var isPresentingBulkSheet = false
    @State private var prefill: AppNavigationState.Prefill?

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if viewModel.servers.isEmpty {
                    ServerEmptyState(
                        title: "No Servers",
                        systemImage: "server.rack",
                        description: "Add a server to manage nginx, systemd services, logs, the firewall and stats over SSH."
                    ) {
                        Button("Add Server…") { viewModel.isPresentingAddSheet = true }
                            .mainButton()
                    }
                } else if viewModel.groupedServers.isEmpty {
                    ContentUnavailableView.search(text: viewModel.searchText)
                } else {
                    List {
                        ForEach(viewModel.groupedServers, id: \.group) { entry in
                            Section {
                                ForEach(Array(entry.items.enumerated()), id: \.element.id) { index, server in
                                    RemoteServerRowView(
                                        server: server,
                                        isTesting: server.id.map { viewModel.testingServerIds.contains($0) } ?? false,
                                        resultMessage: server.id.flatMap { viewModel.testResultMessages[$0] },
                                        testPassed: server.id.map { viewModel.testPassedIds.contains($0) } ?? false,
                                        onOpenDetail: { if let id = server.id { navigationPath.append(id) } },
                                        onTest: { viewModel.testConnection(server) },
                                        onEdit: { viewModel.editingServer = server },
                                        onDelete: { viewModel.pendingDeleteId = server.id }
                                    )
                                    .cardRow(isFirst: index == 0, isLast: index == entry.items.count - 1)
                                }
                            } header: {
                                CardHeader(title: Text(entry.group), count: entry.items.count)
                            }
                        }
                    }
                    .listStyle(.inset)
                    .themedPage()
                }
            }
            .pageTitle("Server Manager")
            .navigationDestination(for: Int64.self) { serverId in
                RemoteServerDetailView(serverId: serverId)
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Button("Export…") { viewModel.exportServers() }
                            .disabled(viewModel.servers.isEmpty)
                        Button("Import…") { viewModel.importServers() }
                    } label: {
                        Label("Import/Export", systemImage: "square.and.arrow.up.on.square")
                    }
                    .help("Import or export servers as JSON, without credentials")

                    Button {
                        isPresentingBulkSheet = true
                    } label: {
                        Label("Run on Multiple…", systemImage: "bolt.horizontal")
                    }
                    .help("Run one action on several servers at once")
                    .disabled(viewModel.servers.isEmpty)

                    Button {
                        viewModel.isPresentingAddSheet = true
                    } label: {
                        Label("Add Server", systemImage: "plus")
                    }
                    .help("Add a server")
                }
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
                ToolbarItem(placement: .primaryAction) {
                    NativeSearchField(text: $viewModel.searchText, placeholder: AppLocale.string("Search name, host, group"))
                        .frame(minWidth: 180)
                }
            }
        }
        .onAppear { viewModel.start() }
        .onDisappear { viewModel.stop() }
        // Clicking a resource alert opens that server. Mirrors how
        // OverviewView consumes pendingDetailTargetID: the NavigationPath
        // lives here, so the navigation state can only ask, not push.
        .onChange(of: navigationState.pendingDetailServerID, initial: true) { _, newValue in
            guard let serverId = newValue else { return }
            navigationPath.append(serverId)
            navigationState.pendingDetailServerID = nil
        }
        .sheet(isPresented: $isPresentingBulkSheet) {
            RemoteBulkActionSheet(servers: viewModel.servers).environment(\.locale, AppLocale.selected.locale)
        }
        .onChange(of: navigationState.pendingNewServer, initial: true) { _, newValue in
            guard let newValue else { return }
            prefill = newValue
            navigationState.pendingNewServer = nil
            viewModel.isPresentingAddSheet = true
        }
        .sheet(isPresented: $viewModel.isPresentingAddSheet, onDismiss: { prefill = nil }) {
            RemoteServerFormView(mode: .add, prefill: prefill, onSave: { viewModel.addServer($0, sudoPassword: $1) }).environment(\.locale, AppLocale.selected.locale)
        }
        .sheet(item: $viewModel.editingServer) { server in
            RemoteServerFormView(
                mode: .edit(server),
                onUpdate: { updated, newCredential, sudoPassword in
                    viewModel.updateServer(updated, newCredential: newCredential, sudoPassword: sudoPassword)
                }
            )
            .environment(\.locale, AppLocale.selected.locale)
        }
        .alert("Error", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("OK") { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .alert("Import", isPresented: Binding(
            get: { viewModel.infoMessage != nil },
            set: { if !$0 { viewModel.infoMessage = nil } }
        )) {
            Button("OK") { viewModel.infoMessage = nil }
        } message: {
            Text(viewModel.infoMessage ?? "")
        }
        .confirmationDialog(
            "Delete this server?",
            isPresented: Binding(
                get: { viewModel.pendingDeleteId != nil },
                set: { if !$0 { viewModel.pendingDeleteId = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                if let id = viewModel.pendingDeleteId { viewModel.delete(id: id) }
                viewModel.pendingDeleteId = nil
            }
            Button("Cancel", role: .cancel) { viewModel.pendingDeleteId = nil }
        } message: {
            Text("This removes the server and its stored credential from Keychain. This can't be undone.")
        }
    }
}

/// One server: the whole row opens it, and the actions a user looks for
/// first sit on the row itself instead of only in the context menu.
struct RemoteServerRowView: View {
    let server: RemoteServer
    let isTesting: Bool
    let resultMessage: String?
    let testPassed: Bool
    let onOpenDetail: () -> Void
    let onTest: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    private var name: some View { Text(server.name).font(.headline).lineLimit(1) }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "server.rack")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(Theme.well, in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                // The name comes first: badges that don't fit beside it go
                // under it instead of squeezing it out.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        name
                        ServerBadges(server: server)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        name
                        ServerBadges(server: server)
                    }
                }
                Text(verbatim: "\(server.username)@\(server.host):\(server.port)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let resultMessage {
                    Label {
                        Text(verbatim: resultMessage).lineLimit(2)
                    } icon: {
                        Image(systemName: testPassed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    }
                    .font(.caption)
                    .foregroundStyle(testPassed ? Theme.good : Theme.bad)
                }
            }
            Spacer(minLength: 8)
            if isTesting {
                ProgressView().controlSize(.small)
            }
            Button("Test", action: onTest)
                .disabled(isTesting)
                .help("Connect and check the sign-in works")
            Button(action: onEdit) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Edit")
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.leading, 16)
        .padding(.trailing, 18)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpenDetail)
        .contextMenu {
            Button("Open", action: onOpenDetail)
            Button("Test Connection", action: onTest)
            Button("Edit…", action: onEdit)
            Divider()
            Button("Delete…", role: .destructive, action: onDelete)
        }
    }
}
