import SignalBarCore
import Foundation
import Observation

/// Drives the Overview list: search/filter/grouping over `TargetOverview`,
/// selection for bulk actions, and every CRUD/pause/check-now/export-import
/// action the Overview UI needs.
///
/// `overviews` is kept live by GRDB's `ValueObservation` (`observeOverview()`)
/// rather than polling on a timer — it re-emits automatically whenever the
/// Scheduler (or any CRUD action here) commits a change to the observed
/// tables, so the list updates the instant the DB changes instead of up to
/// 5s late.
@MainActor
@Observable
final class OverviewViewModel {
    static let ungroupedLabel = TagGrouping.ungroupedLabel

    static let shared = OverviewViewModel(
        repo: AppDatabase.shared.map { TargetRepository(dbQueue: $0.dbQueue) },
        historyRepo: AppDatabase.shared.map { HistoryRepository(dbQueue: $0.dbQueue) }
    )

    private let repo: TargetRepository?
    private let historyRepo: HistoryRepository?
    private var observationTask: Task<Void, Never>?

    var overviews: [TargetOverview] = [] {
        didSet { summary = DomainSummary(overviews) }
    }
    private(set) var summary = DomainSummary()

    /// Each domain's last 24 hours, and since when the ones that are down
    /// have been failing.
    private(set) var timelines: [Int64: DayTimeline] = [:]
    private(set) var outages: [Int64: Outage] = [:]
    /// Every watched domain's day as one, for the heartbeat.
    private(set) var combinedTimeline: DayTimeline?
    /// How far back the rows and the head of the page look.
    var range: HistoryRange = .day {
        // Read at once, in a few milliseconds: the rows change in one step
        // and are never blank in between.
        didSet { if range != oldValue, observationTask != nil { show(readActivity()) } }
    }
    /// The ranges there is something to show for.
    private(set) var ranges = HistoryRange.available(firstDay: nil, selected: .day)
    /// Every domain's days; `nil` for the last 24 hours.
    private(set) var history: RangeOverview?
    private var activityTask: Task<Void, Never>?
    private var activityIsStale = false

    var searchText = ""
    var statusFilters: Set<TargetStatus> = []
    var selection: Set<Int64> = []
    var errorMessage: String?
    var editingTarget: Target?
    var isPresentingAddSheet = false

    /// Set by the row context-menu "Delete" to hold off the actual delete
    /// until the confirmationDialog (driven by this ID) is confirmed —
    /// matches the confirm-before-delete pattern SettingsView already uses
    /// for "Clear All Domains".
    var pendingDeleteId: Int64?
    /// Same idea for the toolbar's bulk "Delete" over `selection`.
    var isPresentingDeleteSelectedConfirm = false

    /// IDs currently mid-flight in a "Check Now"/"Check All Now" call.
    /// `Scheduler.checkNow` has no in-progress signal of its own (it's a
    /// fire-and-forget `async` call whose results surface later via the
    /// `observeOverview()` DB observation) — this is purely a UI-layer flag
    /// so a row/toolbar button can show a spinner while the network check
    /// it kicked off is still running.
    var checkingIds: Set<Int64> = []
    var isCheckingAll = false

    init(repo: TargetRepository?, historyRepo: HistoryRepository?) {
        self.repo = repo
        self.historyRepo = historyRepo
    }

    /// How many times the page has appeared without going away. When the
    /// window opens, SwiftUI reports it as appearing twice and then
    /// disappearing once while it stays on screen; stopping on that one
    /// would leave the page without live updates.
    private var viewers = 0

    func start() {
        viewers += 1
        guard observationTask == nil, let repo else { return }

        // `ValueObservation`'s first emission always arrives asynchronously
        // (it's dispatched to GRDB's reader queue, even for the initial
        // fetch), so without this the List starts empty and jumps to N rows
        // moments after first appearing. That 0-rows-to-N-rows transition is
        // exactly what triggers AppKit's `NSTableView` (which backs `List`
        // on macOS) into caching the wrong row heights until a scroll forces
        // it to recompute — the "squished/overlapping rows on launch" bug.
        // A synchronous prefetch means the List already has real data on
        // its very first layout pass, so that transition never happens.
        overviews = (try? repo.overview()) ?? overviews
        if range != .day { show(readActivity()) }
        reloadActivity()

        observationTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await snapshot in repo.observeOverview() {
                    guard !Task.isCancelled else { break }
                    self.overviews = snapshot
                    self.reloadActivity()
                }
            } catch {
                // Observation stream failed (e.g. DB connection dropped) —
                // leave the last known snapshot in place rather than crash.
            }
        }
    }

    func stop() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        observationTask?.cancel()
        observationTask = nil
        activityTask?.cancel()
        activityTask = nil
    }

    /// Reads the bars again, off the main thread. Checking many domains
    /// changes the list many times in a second; the bars follow at most
    /// every two seconds, and always once after the last change.
    private func reloadActivity() {
        activityIsStale = true
        guard activityTask == nil, let repo else { return }
        activityTask = Task { [weak self] in
            while let self, self.activityIsStale, !Task.isCancelled {
                self.activityIsStale = false
                let read = self.activityReader()
                let loaded = await Task.detached { read() }.value
                guard !Task.isCancelled else { return }
                // Another range was chosen, and shown, in the meantime.
                if loaded.range == self.range { self.show(loaded) }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard !Task.isCancelled else { return }
            self?.activityTask = nil
        }
    }

    /// What the bars, the strips and the banners are drawn from.
    private struct Activity: Sendable {
        var range: HistoryRange
        var timelines: [Int64: DayTimeline]?
        var outages: [Int64: Outage]?
        var firstDay: Int?
        var history: RangeOverview?
    }

    /// The bars are only read while they are shown, and so are the days.
    private func activityReader() -> @Sendable () -> Activity {
        let repo = repo, historyRepo = historyRepo, range = range, down = summary.down.map(\.id)
        return {
            let overview = try? historyRepo?.overview(range: range)
            return Activity(
                range: range,
                timelines: range == .day ? try? repo?.dayTimelines() : nil,
                outages: try? repo?.outages(targetIds: down),
                firstDay: overview?.firstDay,
                history: range == .day ? nil : overview.map { RangeOverview($0, range: range) }
            )
        }
    }

    private func readActivity() -> Activity { activityReader()() }

    /// What could not be read stays as it was.
    private func show(_ activity: Activity) {
        if let timelines = activity.timelines, timelines != self.timelines {
            self.timelines = timelines
            combinedTimeline = DayTimeline.combined(Array(timelines.values))
        }
        if let outages = activity.outages, outages != self.outages { self.outages = outages }
        if activity.history != nil || range == .day, activity.history != history { history = activity.history }
        let ranges = HistoryRange.available(firstDay: activity.firstDay, selected: range)
        if ranges != self.ranges { self.ranges = ranges }
    }

    // MARK: - Search / filter / grouping

    var filteredGroups: [(group: String, items: [TargetOverview])] {
        let filtered = overviews.filter { overview in
            let matchesSearch = searchText.isEmpty
                || overview.target.name.localizedCaseInsensitiveContains(searchText)
                || overview.target.url.localizedCaseInsensitiveContains(searchText)
            let matchesStatus = statusFilters.isEmpty || statusFilters.contains(TargetStatus(overview: overview))
            return matchesSearch && matchesStatus
        }
        return TagGrouping.groups(filtered, preferredOrder: currentGroupOrder()) { $0.target.groupTag }
    }

    private func currentGroupOrder() -> [String] {
        guard let repo else { return [] }
        return (try? repo.groupOrder()) ?? []
    }

    // MARK: - CRUD

    func addTarget(_ input: NewTargetInput) {
        guard let repo else { return }
        do {
            // Checked at once: otherwise it reads "Unchecked" until the
            // scheduler's next round, which can be a while when that is slow.
            if let id = try repo.add(input).id { checkNow(id: id) }
        } catch RepositoryError.duplicateURL {
            errorMessage = "A target with this URL already exists."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateTarget(_ target: Target) {
        guard let repo else { return }
        do {
            _ = try repo.update(target)
        } catch RepositoryError.duplicateURL {
            errorMessage = "A target with this URL already exists."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func delete(id: Int64) {
        guard let repo else { return }
        try? repo.delete(id: id)
        selection.remove(id)
    }

    func deleteSelected() {
        guard let repo, !selection.isEmpty else { return }
        try? repo.delete(ids: Array(selection))
        selection.removeAll()
    }

    func setEnabledForSelection(_ enabled: Bool) {
        guard let repo, !selection.isEmpty else { return }
        try? repo.setEnabled(ids: Array(selection), enabled: enabled)
    }

    func toggleEnabled(_ overview: TargetOverview) {
        guard let repo, let id = overview.target.id else { return }
        try? repo.setEnabled(ids: [id], enabled: !overview.target.enabled)
    }

    func setMuted(_ muted: Bool, id: Int64) {
        guard let repo else { return }
        try? repo.setAlertsMuted(id: id, muted: muted)
        if !muted { Task { await AppScheduler.shared?.alertIfStillDown(targetId: id) } }
    }

    // MARK: - Pause / resume

    func pause(id: Int64, duration: TimeInterval?) {
        guard let repo else { return }
        try? repo.pause(id: id, until: duration.map { Date().addingTimeInterval($0) })
    }

    func resume(id: Int64) {
        guard let repo else { return }
        try? repo.resume(id: id)
    }

    // MARK: - Ordering / grouping

    /// Reorders `items` (one group's rows) in place while preserving every
    /// other group's relative position in the shared `sort_order` sequence.
    func moveWithinGroup(_ items: [TargetOverview], from source: IndexSet, to destination: Int) {
        guard let repo else { return }
        var reordered = items.map { $0.target.id ?? -1 }
        reordered.move(fromOffsets: source, toOffset: destination)

        var allIds = overviews.map { $0.target.id ?? -1 }
        let groupIds = Set(reordered)
        var cursor = 0
        for index in allIds.indices where groupIds.contains(allIds[index]) {
            allIds[index] = reordered[cursor]
            cursor += 1
        }
        _ = try? repo.reorder(ids: allIds)
    }

    func moveToGroup(id: Int64, group: String) {
        guard let repo, var target = overviews.first(where: { $0.target.id == id })?.target else { return }
        target.groupTag = (group == Self.ungroupedLabel) ? nil : group
        _ = try? repo.update(target)
    }

    func renameGroup(from oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard let repo, !trimmed.isEmpty, trimmed != oldName else { return }
        try? repo.renameGroup(from: oldName, to: trimmed)
    }

    // MARK: - Check now

    func checkNow(id: Int64) {
        checkingIds.insert(id)
        Task {
            await AppScheduler.shared?.checkNow(targetIds: [id])
            checkingIds.remove(id)
        }
    }

    func checkAllNow() {
        let ids = overviews.compactMap { $0.target.id }
        guard !ids.isEmpty else { return }
        checkingIds.formUnion(ids)
        isCheckingAll = true
        Task {
            await AppScheduler.shared?.checkNow(targetIds: ids)
            checkingIds.subtract(ids)
            isCheckingAll = false
        }
    }

    // MARK: - Export / import

    func exportTargets() {
        guard let repo else { return }
        if let failure = JSONDocumentPanel.export(suggestedName: "dkb-monitor-targets.json", makeData: {
            try TargetPortability.export(targets: try repo.list())
        }) {
            errorMessage = failure
        }
    }

    func importTargets() {
        guard let repo else { return }
        if let failure = JSONDocumentPanel.import(apply: { data in
            try TargetPortability.importInto(repo, data: data)
        }) {
            errorMessage = failure
        }
    }

    /// Ports the old Tauri Settings page's destructive "Clear All Domains"
    /// action (`AlertsDataSettingsPage.handleClearAll`) — there was no
    /// equivalent bulk-wipe here yet, only per-row/selection delete from the
    /// Overview list.
    func clearAllTargets() {
        guard let repo else { return }
        do {
            let ids = try repo.list().compactMap(\.id)
            guard !ids.isEmpty else { return }
            try repo.delete(ids: ids)
        } catch {
            errorMessage = "Clear all failed: \(error.localizedDescription)"
        }
    }
}

/// The days of every domain, ready to draw.
struct RangeOverview: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        var cells: [DayStrip.Cell]
        var summary: RangeSummary
        /// What VoiceOver says about them.
        var spoken: String
    }

    let range: HistoryRange
    /// Only domains with a check in the range.
    private(set) var rows: [Int64: Row] = [:]
    /// All of them together.
    private(set) var cells: [DayStrip.Cell] = []
    private(set) var total = RangeSummary()
    /// Outages long enough to be told about.
    private(set) var incidents = 0
    /// While the days are still being added up for the first time.
    let building: HistoryProgress?
    /// The same in every row, put together once: a list being scrolled spent
    /// more time on translating it than on drawing.
    let uptimeHelp: String

    init(_ overview: OverviewHistory, range: HistoryRange, now: Date = Date()) {
        self.range = range
        let title = AppLocale.string(range.title)
        uptimeHelp = AppLocale.string("\(title): uptime, and how much of the time was watched")
        building = overview.building
        let blank = DayStrip.blank(count: range.rawValue, now: now)
        for (id, history) in overview.histories where !history.days.isEmpty {
            let incidents = history.incidents.count { $0.isConfirmed(threshold: overview.alertThreshold) }
            rows[id] = Row(
                cells: DayStrip.fill(blank, with: history.days), summary: history.summary,
                spoken: range.spoken(history.summary, incidents: incidents)
            )
            total.upSecs += history.summary.upSecs
            total.downSecs += history.summary.downSecs
            total.spanSecs += history.summary.spanSecs
            self.incidents += incidents
        }
        cells = DayStrip.combined(rows.values.map(\.cells))
    }
}
