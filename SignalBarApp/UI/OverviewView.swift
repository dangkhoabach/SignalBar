import SignalBarCore
import SwiftUI

struct OverviewView: View {
    @Bindable private var viewModel = OverviewViewModel.shared
    @Bindable private var navigationState = AppNavigationState.shared
    @Bindable private var settings = SettingsViewModel.shared
    @State private var navigationPath = NavigationPath()
    @State private var renamingGroup: String?
    @State private var renameText = ""
    @State private var prefill: AppNavigationState.Prefill?
    @State private var listWidth: CGFloat = 800
    @AppStorage(HistoryRange.storageKey) private var range = HistoryRange.day

    /// Past this many, the rest are one click away: with a whole network
    /// down, a banner for each would push the list out of the window.
    private static let bannerLimit = 3

    var body: some View {
        NavigationStack(path: $navigationPath) {
            List(selection: $viewModel.selection) {
                if !viewModel.overviews.isEmpty {
                    DomainsHero(viewModel: viewModel, range: $range, width: listWidth)
                        .pageRow(top: 0, bottom: 14)
                }
                // Its own kind of id: with the domain's, List takes the banner and
                // the domain's row further down for one and the same.
                ForEach(viewModel.summary.down.prefix(Self.bannerLimit), id: \.bannerID) { overview in
                    DownBanner(overview: overview, outage: viewModel.outages[overview.id], viewModel: viewModel) {
                        navigationPath.append(overview.id)
                    }
                    .pageRow(top: 0, bottom: 8)
                }
                if viewModel.summary.down.count > Self.bannerLimit {
                    Button("Show All \(viewModel.summary.down.count) That Are Down") { viewModel.statusFilters = [.down] }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.accent)
                        .pageRow(top: 0, bottom: 8)
                }
                ForEach(viewModel.filteredGroups, id: \.group) { entry in
                    Section {
                        ForEach(Array(entry.items.enumerated()), id: \.element.id) { index, overview in
                            TargetRowView(overview: overview, timeline: viewModel.timelines[overview.id],
                                          history: viewModel.history,
                                          viewModel: viewModel, listWidth: listWidth,
                                          sslWarningDays: settings.settings.sslAlertThresholdDays) {
                                navigationPath.append(overview.id)
                            }
                            .cardRow(isFirst: index == 0, isLast: index == entry.items.count - 1,
                                     isSelected: viewModel.selection.contains(overview.id))
                            .tag(overview.id)
                            .draggable(TargetDragItem(id: overview.id))
                        }
                        .onMove { indices, newOffset in
                            viewModel.moveWithinGroup(entry.items, from: indices, to: newOffset)
                        }
                    } header: {
                        CardHeader(title: Text(entry.group), count: entry.items.count)
                            .contextMenu {
                                Button("Rename Group…") {
                                    renamingGroup = entry.group
                                    renameText = entry.group
                                }
                            }
                            .dropDestination(for: TargetDragItem.self) { items, _ in
                                for item in items { viewModel.moveToGroup(id: item.id, group: entry.group) }
                                return true
                            }
                    }
                }
            }
            // Zebra striping (alternatesRowBackgrounds) fills the List's
            // entire remaining height with bands sized to NSTableView's
            // default row height, which doesn't match this list's taller
            // rows. Plain .inset keeps the same insets without that.
            .listStyle(.inset)
            .themedPage()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
            .overlay { emptyState }
            .pageTitle("Domains")
            .navigationDestination(for: Int64.self) { targetId in
                TargetDetailView(targetId: targetId)
            }
            .toolbar {
                overviewToolbarContent
            }
        }
        .onAppear {
            settings.loadIfNeeded()
            viewModel.range = range
            viewModel.start()
        }
        .onChange(of: range) { _, new in viewModel.range = new }
        .onDisappear { viewModel.stop() }
        // `initial`: from another page, the page is made with the request
        // already waiting, and no change follows.
        .onChange(of: navigationState.pendingDetailTargetID, initial: true) { _, newValue in
            guard let id = newValue else { return }
            navigationPath.append(id)
            navigationState.pendingDetailTargetID = nil
        }
        .onChange(of: navigationState.pendingNewTarget, initial: true) { _, newValue in
            guard let newValue else { return }
            prefill = newValue
            navigationState.pendingNewTarget = nil
            viewModel.isPresentingAddSheet = true
        }
        .sheet(isPresented: $viewModel.isPresentingAddSheet, onDismiss: { prefill = nil }) {
            TargetFormView(mode: .add, prefill: prefill) { input in viewModel.addTarget(input) }
        }
        .sheet(item: $viewModel.editingTarget) { target in
            TargetFormView(mode: .edit(target)) { input in
                var updated = target
                updated.name = input.name
                updated.url = input.url
                updated.groupTag = input.groupTag
                updated.checkIntervalSecs = input.checkIntervalSecs
                updated.checkHTTP = input.checkHTTP
                updated.expectedStatus = input.expectedStatus
                updated.checkSSL = input.checkSSL
                updated.checkDomain = input.checkDomain
                updated.customPath = input.customPath
                updated.expectedBodyContains = input.expectedBodyContains
                viewModel.updateTarget(updated)
            }
        }
        .alert("Rename Group", isPresented: Binding(
            get: { renamingGroup != nil },
            set: { if !$0 { renamingGroup = nil } }
        )) {
            TextField("Group name", text: $renameText)
            Button("Cancel", role: .cancel) { renamingGroup = nil }
            Button("Rename") {
                if let old = renamingGroup { viewModel.renameGroup(from: old, to: renameText) }
                renamingGroup = nil
            }
        }
        .alert("Error", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .confirmationDialog(
            "Delete Target?",
            isPresented: Binding(
                get: { viewModel.pendingDeleteId != nil },
                set: { if !$0 { viewModel.pendingDeleteId = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let id = viewModel.pendingDeleteId { viewModel.delete(id: id) }
                viewModel.pendingDeleteId = nil
            }
        } message: {
            Text("This permanently deletes this domain and its history. This cannot be undone.")
        }
        .confirmationDialog(
            "Delete Selected Targets?",
            isPresented: $viewModel.isPresentingDeleteSelectedConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { viewModel.deleteSelected() }
        } message: {
            Text("This permanently deletes every selected domain and its history. This cannot be undone.")
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if viewModel.overviews.isEmpty {
            ContentUnavailableView {
                Label("No domains yet.", systemImage: "waveform.path.ecg")
            } description: {
                Text("Add a domain to check its answers, response time and SSL certificate.")
            } actions: {
                Button("Add Domain…") { viewModel.isPresentingAddSheet = true }.mainButton()
            }
        } else if viewModel.filteredGroups.isEmpty {
            ContentUnavailableView.search(text: viewModel.searchText).padding(.top, 160)
        }
    }

    /// A real `.toolbar` (not a hand-drawn `HStack`) so these actions merge
    /// into the window's title bar chrome like any system app — this also
    /// picks up the Liquid Glass toolbar material automatically on macOS 26+
    /// without any extra styling on our part.
    @ToolbarContentBuilder
    private var overviewToolbarContent: some ToolbarContent {
        // No "N selected" label: on a Liquid Glass toolbar, macOS wraps
        // every item — plain text included — in the same pill-shaped
        // control chrome, so a text label ends up looking like a
        // non-functional button. Selection is already visible from the
        // highlighted rows, matching how Mail/Photos handle bulk-selection
        // toolbars (buttons only, no count label).
        if !viewModel.selection.isEmpty {
            ToolbarItemGroup(placement: .automatic) {
                Button("Enable") { viewModel.setEnabledForSelection(true) }
                Button("Disable") { viewModel.setEnabledForSelection(false) }
                Button(role: .destructive) { viewModel.isPresentingDeleteSelectedConfirm = true } label: { Text("Delete") }
            }
        }

        // The actual push-to-the-right: a *flexible* spacer consumes all
        // the toolbar's remaining width at this exact point in the
        // sequence, shoving everything declared after it to the trailing
        // edge. `.navigation`/`.primaryAction` placements alone only
        // control which customizable "section" an item belongs to — they
        // don't add any gap between sections, which is why Import/Export,
        // Add, and Search were still rendering bunched up on the left next
        // to Filter/Check All Now before this was added. Pre-macOS 26 has
        // no flexible toolbar spacer API in SwiftUI, so this group still
        // renders left-packed there — same tradeoff already accepted for
        // the `ToolbarSpacer(.fixed, ...)` below.
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible, placement: .primaryAction)
        }

        // Search stands alone: without an explicit boundary, macOS's Liquid
        // Glass toolbar merges the native buttons next to the search field's
        // custom view into one shared glass container, even though they're
        // different items. `ToolbarSpacer` (macOS 26+) is Apple's own API
        // for forcing a break in that grouping — on macOS <26 there's no
        // Liquid Glass merging to begin with.
        //
        // The toolbar puts what doesn't fit into its » menu from the end, so
        // in a narrow window adding a domain moves to the front and the
        // buttons that can wait to the back.
        if listWidth < Self.narrowWidth {
            addItem
            itemGap
            searchItem
            itemGap
            listActions
        } else {
            listActions
            itemGap
            searchItem
            itemGap
            addItem
        }
    }

    private static let narrowWidth: CGFloat = 680

    @ToolbarContentBuilder
    private var itemGap: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
    }

    /// Filter, Import/Export and Check All.
    private var listActions: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                ForEach(TargetStatus.allCases, id: \.self) { status in
                    Toggle(status.localizedLabel, isOn: Binding(
                        get: { viewModel.statusFilters.contains(status) },
                        set: { isOn in
                            if isOn { viewModel.statusFilters.insert(status) } else { viewModel.statusFilters.remove(status) }
                        }
                    ))
                }
            } label: {
                Label(viewModel.statusFilters.isEmpty ? "All statuses" : "\(viewModel.statusFilters.count) filter(s)", systemImage: "line.3.horizontal.decrease.circle")
            }

            Menu {
                Button("Export…") { viewModel.exportTargets() }
                Button("Import…") { viewModel.importTargets() }
            } label: {
                Label("Import/Export", systemImage: "square.and.arrow.up.on.square")
            }

            Button {
                viewModel.checkAllNow()
            } label: {
                if viewModel.isCheckingAll {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Check All Now", systemImage: "arrow.clockwise")
                }
            }
            .disabled(viewModel.isCheckingAll)
        }
    }

    private var searchItem: some ToolbarContent {
        // A real `NSSearchField` bridge instead of `.searchable`: that
        // modifier only works reliably when attached to the top-level
        // `NavigationSplitView` on macOS (nested `NavigationStack`s don't
        // render it at all), but attaching it there with a condition to
        // scope it to just this screen turned out to be unreliable — SwiftUI
        // doesn't consistently treat the if/else branches of a
        // conditionally-applied `.searchable` as the same view, so it kept
        // leaking onto Target Detail. A hand-rolled `TextField` avoided that
        // leak but never quite matched the system search field's bezel —
        // `NativeSearchField` is the actual control, so it matches exactly.
        ToolbarItem(placement: .primaryAction) {
            NativeSearchField(text: $viewModel.searchText, placeholder: AppLocale.string("Search domains"))
                .frame(minWidth: 200)
        }
    }

    private var addItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            // A plain, unstyled `Button` — same as Filter/Check All/
            // Import-Export above — so the system gives it the identical
            // native round toolbar-button chrome. Every previous attempt
            // that customized this button's style/background (`.plain` +
            // manual `Circle()`) stopped looking like a "real" toolbar
            // control to the system, so it got wrapped in the same generic
            // glass backing as the search field's raw `TextField` next to
            // it, and the two generic backings fused into one shape.
            Button {
                viewModel.isPresentingAddSheet = true
            } label: {
                Label("Add Target", systemImage: "plus")
            }
        }
    }
}

/// The page's headline: how many domains are up, and their pulse.
private struct DomainsHero: View {
    let viewModel: OverviewViewModel
    @Binding var range: HistoryRange
    let width: CGFloat

    @Environment(\.locale) private var locale

    var body: some View {
        let summary = viewModel.summary
        HStack(spacing: 28) {
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    Group {
                        if summary.monitored == 0 {
                            Text("None watched")
                        } else if summary.macOffline > 0 {
                            Text("Mac offline")
                        } else {
                            Text("\(summary.up) of \(summary.monitored) up")
                        }
                    }
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .tracking(-1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                    TimelineView(.periodic(from: .now, by: 10)) { context in
                        checked(summary, now: context.date).foregroundStyle(Theme.muted).lineLimit(2)
                    }
                }
                .accessibilityElement(children: .combine)
                rangeMenu
            }
            .frame(width: min(max(width * 0.3, 200), 290), alignment: .leading)
            Group {
                if let history = viewModel.history {
                    days(history)
                } else {
                    HeartbeatView(timeline: viewModel.combinedTimeline, lastCheckedAt: summary.lastCheckedAt, isDown: !summary.down.isEmpty)
                }
            }
            .frame(height: 104)
        }
        .padding(.leading, 4)
    }

    private var rangeMenu: some View {
        Menu {
            Picker("Period", selection: $range) {
                ForEach(viewModel.ranges, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Text(range.title)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
            }
            .fontWeight(.medium)
            .foregroundStyle(Theme.accent)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(Text("Period"))
        .accessibilityValue(Text(range.title))
    }

    /// Every domain's days as one strip, over what they add up to.
    private func days(_ history: RangeOverview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            DayStrip(cells: history.cells, summary: history.range.spoken(history.total, incidents: history.incidents), isTotal: true)
                .frame(maxHeight: 58)
                // Room for the text above the cell under the pointer.
                .padding(.top, 14)
            total(history).font(.system(size: 13).monospacedDigit()).foregroundStyle(Theme.muted).lineLimit(2)
        }
    }

    private func total(_ history: RangeOverview) -> Text {
        if let building = history.building { return building.title }
        guard let percent = history.total.uptimePercent else { return Text("No checks in this period.") }
        let figure = Text(verbatim: UptimeText.percent(percent)).fontWeight(.semibold).foregroundStyle(.primary)
        let line = Text("\(history.range.over(figure)) · \(Text("\(history.incidents) incidents"))")
        guard let watched = history.total.watchedPercent, watched < 95 else { return line }
        return Text("\(line) · \(Text("watched \(watched)%"))")
    }

    private func checked(_ summary: DomainSummary, now: Date) -> Text {
        guard let last = summary.lastCheckedAt else { return Text("Not checked yet") }
        if summary.macOffline > 0 { return Text("Domains are checked again as soon as this Mac has a network.") }
        let style = Date.RelativeFormatStyle(presentation: .named, unitsStyle: .abbreviated, locale: locale)
        let ago = min(last, now).formatted(style)
        guard let average = summary.averageMs else { return Text("Checked \(ago)") }
        return Text("Checked \(ago), \(Int(average.rounded())) ms average")
    }
}

private extension TargetOverview {
    var bannerID: String { "banner-\(id)" }
}
