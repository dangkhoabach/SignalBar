import SwiftUI

/// Sidebar (Domains/Server Manager, the Network pages, Settings) + content — Settings is a regular
/// sidebar tab so the app menu (Cmd+,) and the menu bar's "Settings…" both
/// land in the same place instead of a separate `Settings {}` window.
///
/// Sidebar styling ported from MediaCatch's `ContentView`
/// (`native/MediaCatchApp/UI/ContentView.swift`): unselected row icons
/// dimmed to `.secondary` so the selected one reads as "lit up" against
/// them, a resizable min/ideal column width instead of a fixed one, and an
/// explicit `@FocusState` that's reclaimed after every tab switch — without
/// it, switching tabs drops first-responder off the sidebar `List` and its
/// selection pill renders in the gray "inactive window" style instead of
/// accent blue, even though the window itself is still key.
struct ContentView: View {
    @Bindable private var navigationState = AppNavigationState.shared
    @Bindable private var status = MenuBarStatusViewModel.shared
    @FocusState private var sidebarFocused: Bool

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(
                get: { navigationState.sidebarSelection },
                set: { if let newValue = $0 { navigationState.sidebarSelection = newValue } }
            )) {
                Section("Monitoring") {
                    ForEach([SidebarSection.domains, .remoteServers]) { row($0) }
                }
                Section("Network") {
                    ForEach([SidebarSection.connection, .networkDevices, .networkAddresses, .networks, .tools]) { row($0) }
                }
            }
            // Settings is pinned under the list, as in the author's other apps.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SidebarSettingsRow(isSelected: navigationState.sidebarSelection == .settings) {
                    navigationState.sidebarSelection = .settings
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
            .focused($sidebarFocused)
        } detail: {
            // The container keeps each page's navigation stack its own. Placed
            // straight in the column, they share the column's path: a page
            // opened from a Settings sub-page came out blank.
            ZStack {
                switch navigationState.sidebarSelection {
                case .domains:
                    OverviewView()
                case .remoteServers:
                    RemoteServerListView()
                case .connection:
                    ConnectionView()
                case .networkDevices:
                    NetworkDevicesView()
                case .networkAddresses:
                    NetworkAddressesView()
                case .networks:
                    NetworksView()
                case .tools:
                    ToolsView()
                case .settings:
                    SettingsView()
                }
            }
        }
        .scrollContentBackground(.hidden)
        .frame(minWidth: 760, minHeight: 480)
        .groupBoxStyle(CardGroupBoxStyle())
        .tint(Theme.accent)
        .onAppear { sidebarFocused = true }
        .onChange(of: navigationState.sidebarSelection) { _, _ in sidebarFocused = true }
    }

    private func row(_ section: SidebarSection) -> some View {
        let isSelected = section == navigationState.sidebarSelection
        return Label {
            Text(section.title).fontWeight(isSelected ? .semibold : .regular)
        } icon: {
            Image(systemName: section.systemImage)
                .foregroundStyle(isSelected ? Theme.accent : Theme.muted)
        }
        .badge(badge(section))
        .background(PlainSelection())
        .listRowBackground(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? Theme.accentSoft : .clear)
                .padding(.horizontal, 10)
        )
        .tag(section)
    }

    /// What needs a look on a page, so it shows from any other page.
    private func badge(_ section: SidebarSection) -> Text? {
        switch section {
        case .domains where !status.downTargets.isEmpty:
            Text("\(status.downTargets.count) down").foregroundStyle(Theme.bad).fontWeight(.semibold)
        case .networkDevices where (status.network?.newRecently ?? 0) > 0:
            Text("\(status.network?.newRecently ?? 0) new").foregroundStyle(Theme.accent).fontWeight(.semibold)
        default:
            nil
        }
    }
}
