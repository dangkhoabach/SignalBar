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
                    ContentUnavailableView(
                        "No Servers",
                        systemImage: "server.rack",
                        description: Text("Add a server to manage nginx, systemd services, logs, and stats over SSH.")
                    )
                } else {
                    List {
                        ForEach(viewModel.groupedServers, id: \.group) { entry in
                            Section {
                                ForEach(entry.items) { server in
                                    RemoteServerRowView(
                                        server: server,
                                        isTesting: server.id.map { viewModel.testingServerIds.contains($0) } ?? false,
                                        resultMessage: server.id.flatMap { viewModel.testResultMessages[$0] },
                                        onOpenDetail: { if let id = server.id { navigationPath.append(id) } },
                                        onTest: { viewModel.testConnection(server) },
                                        onEdit: { viewModel.editingServer = server },
                                        onDelete: { viewModel.pendingDeleteId = server.id }
                                    )
                                }
                            } header: {
                                Text(entry.group) + Text(" (\(entry.items.count))").foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .listStyle(.inset)
                }
            }
            .navigationTitle("Server Manager")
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

                    Button {
                        isPresentingBulkSheet = true
                    } label: {
                        Label("Run on Multiple…", systemImage: "bolt.horizontal")
                    }
                    .disabled(viewModel.servers.isEmpty)

                    Button {
                        viewModel.isPresentingAddSheet = true
                    } label: {
                        Label("Add Server", systemImage: "plus")
                    }
                }
            }
        }
        .onAppear { viewModel.start() }
        .onDisappear { viewModel.stop() }
        // Clicking a resource alert opens that server. Mirrors how
        // OverviewView consumes pendingDetailTargetID: the NavigationPath
        // lives here, so the navigation state can only ask, not push.
        .onChange(of: navigationState.pendingDetailServerID) { _, newValue in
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

private struct RemoteServerRowView: View {
    let server: RemoteServer
    let isTesting: Bool
    let resultMessage: String?
    let onOpenDetail: () -> Void
    let onTest: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.name).font(.headline)
                    Text("\(server.username)@\(server.host):\(String(server.port))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture { onOpenDetail() }
                Spacer()
                if server.hostKeyFingerprint != nil {
                    Image(systemName: "checkmark.shield")
                        .foregroundStyle(.green)
                        .help("Host key pinned")
                }
                Button {
                    onTest()
                } label: {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Test connection")
                    }
                }
                .disabled(isTesting)
            }
            if let resultMessage {
                Text(resultMessage)
                    .font(.caption)
                    .foregroundStyle(resultMessage.hasPrefix("Connected") ? .green : .red)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Edit…", action: onEdit)
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}
