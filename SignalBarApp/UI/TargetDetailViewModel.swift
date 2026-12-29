import AppKit
import SignalBarCore
import Foundation
import Observation

@MainActor
@Observable
final class TargetDetailViewModel {
    private let repo: TargetRepository?
    private let historyRepo: HistoryRepository?
    private(set) var targetId: Int64?
    private var observationTask: Task<Void, Never>?
    private var percentilesTask: Task<Void, Never>?

    private(set) var detail: TargetDetail?
    /// Why the last read failed; what was read before stays.
    private(set) var readError: String?
    /// The days of the range for the strip; empty for the last 24 hours.
    private(set) var cells: [DayStrip.Cell] = []
    private(set) var latency: [LatencyPoint] = []
    /// `nil` while they are read, and when nothing succeeded.
    private(set) var percentiles: LatencyPercentiles?
    private(set) var isReadingPercentiles = false

    var range: HistoryRange = .day {
        didSet { if range != oldValue, observationTask != nil { observe() } }
    }
    /// The day the History table shows, read from the database when chosen.
    var selectedDay: Date = Calendar.current.startOfDay(for: Date()) {
        didSet { if selectedDay != oldValue, observationTask != nil { observe() } }
    }

    /// Every check of `selectedDay`, newest first.
    var dayHistory: [CheckResult] { detail?.dayHistory ?? [] }

    /// One check, or the average of one day.
    struct LatencyPoint: Equatable, Identifiable {
        var date: Date
        var ms: Int
        /// Of a day that is over.
        var p95: Int?
        /// Points with the same number are joined; time without checks ends one.
        var run: Int
        var id: Date { date }
    }

    init(repo: TargetRepository?, historyRepo: HistoryRepository?) {
        self.repo = repo
        self.historyRepo = historyRepo
    }

    /// How many times the page has appeared without going away, see
    /// `OverviewViewModel.viewers`.
    private var viewers = 0
    var isOpen: Bool { viewers > 0 }

    func start(targetId: Int64) {
        viewers += 1
        if self.targetId == targetId, observationTask != nil { return }
        self.targetId = targetId
        observe()
    }

    func stop() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        observationTask?.cancel()
        observationTask = nil
        percentilesTask?.cancel()
        percentilesTask = nil
    }

    func retry() { observe() }

    /// Kept live via GRDB's `ValueObservation` (same pattern as
    /// `OverviewViewModel.start()`) instead of a one-shot load, so the page
    /// stays current for as long as it is open.
    private func observe() {
        guard let repo, let targetId, let day = Calendar.current.dateInterval(of: .day, for: selectedDay) else { return }
        observationTask?.cancel()
        let range = range

        // Synchronous prefetch so the first frame already has data, same
        // reasoning as OverviewViewModel.start().
        do {
            show(try repo.detail(targetId: targetId, range: range, day: day), of: range)
            readError = nil
        } catch {
            readError = error.localizedDescription
        }

        observationTask = Task { [weak self] in
            do {
                for try await snapshot in repo.observeDetail(targetId: targetId, range: range, day: day) {
                    guard !Task.isCancelled else { break }
                    self?.show(snapshot, of: range)
                    // While a history is made it changes a hundred times a second.
                    try await Task.sleep(for: .milliseconds(200))
                }
            } catch {
                // Observation stream failed - leave the last known snapshot in place.
            }
        }
    }

    /// What `percentiles` were read for.
    private var percentilesOf: (target: Int64, range: HistoryRange)?

    private func show(_ snapshot: TargetDetail?, of range: HistoryRange) {
        let isSamePage = percentilesOf.map { $0 == (targetId ?? -1, range) } ?? false
        guard snapshot != detail || !isSamePage else { return }
        detail = snapshot
        let days = snapshot?.history.days ?? []
        cells = range == .day ? [] : DayStrip.cells(days, count: range.rawValue)
        latency = range == .day
            ? Self.points(checks: snapshot?.lastDay ?? [], intervalSecs: snapshot?.target.checkIntervalSecs ?? 0)
            : Self.points(days: days)

        percentilesOf = targetId.map { ($0, range) }
        if range == .day {
            percentilesTask?.cancel()
            isReadingPercentiles = false
            percentiles = LatencyStatistics.percentiles(of: snapshot?.lastDay ?? [])
        } else if !isSamePage {
            readPercentiles(of: range)
        }
    }

    /// Reads every check of the range, up to a tenth of a second for a
    /// frequent one: once for each range chosen, not after every check.
    private func readPercentiles(of range: HistoryRange) {
        percentilesTask?.cancel()
        percentiles = nil
        guard let historyRepo, let targetId else { return }
        isReadingPercentiles = true
        percentilesTask = Task { [weak self] in
            let found = try? await historyRepo.percentiles(targetId: targetId, range: range)
            guard !Task.isCancelled, let self else { return }
            percentiles = found
            isReadingPercentiles = false
        }
    }

    // MARK: - Out of the app

    private(set) var isExporting = false
    /// Not while days are still missing: the figures would be wrong.
    var canExport: Bool { detail.map { $0.building == nil } ?? false && !isExporting }
    /// Why the last export failed.
    var exportError: String?

    /// Asks what to write and where to.
    func export() {
        guard canExport, let historyRepo, let target = detail?.target, let id = target.id else { return }
        let range = range
        isExporting = true
        Task {
            defer { isExporting = false }
            let panel = HistoryExportPanel(range: range) { $0.fileName(for: target.name, range: range) }
            guard let (kind, url) = await panel.run() else { return }
            do { try await historyRepo.export(kind, targetId: id, range: range, to: url) } catch { exportError = error.localizedDescription }
        }
    }

    /// The figures of the page as a few lines for a message.
    var summaryText: String? {
        guard let detail else { return nil }
        let summary = detail.history.summary
        var lines = ["\(detail.target.name) (\(detail.target.url))", range.spoken(summary, incidents: incidents.count)]
        if let average = summary.averageMs {
            lines.append(percentiles.map { AppLocale.string("Response: \(average) ms on average, p95 \($0.p95) ms") }
                ?? AppLocale.string("Response: \(average) ms on average"))
        }
        return lines.joined(separator: "\n")
    }

    func copySummary() {
        guard let summaryText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summaryText, forType: .string)
    }

    // MARK: - What the page shows

    /// Outages long enough to be told about.
    var incidents: [IncidentRecord] {
        guard let detail else { return [] }
        return detail.history.incidents.filter { $0.isConfirmed(threshold: detail.alertThreshold) }
    }

    var briefFailures: [IncidentRecord] {
        guard let detail else { return [] }
        return detail.history.incidents.filter { !$0.isConfirmed(threshold: detail.alertThreshold) }
    }

    var ranges: [HistoryRange] { HistoryRange.available(firstDay: detail?.firstDay, selected: range) }

    /// The oldest day that is kept.
    var firstDay: Date? { detail?.firstDay.flatMap(Calendar.current.date(ofDayKey:)) }

    /// The part of an outage nobody watched, when it is more than the time
    /// between two checks can explain.
    func unwatchedSecs(of incident: IncidentRecord) -> Int? {
        guard let detail, let end = incident.endedAt else { return nil }
        let unwatched = end - incident.startedAt - incident.downSecs
        return unwatched > 2 * detail.target.checkIntervalSecs ? unwatched : nil
    }

    /// Whether the checks of the chosen day were deleted, being too old.
    var isSelectedDayDeleted: Bool {
        guard let detail, detail.retentionDays > 0, detail.dayHistory.isEmpty else { return false }
        return selectedDay < Date(timeIntervalSinceNow: Double(-detail.retentionDays) * 86_400)
    }

    /// Successful checks, oldest first. A gap of more than two intervals is
    /// time nobody watched.
    nonisolated static func points(checks: [CheckResult], intervalSecs: Int) -> [LatencyPoint] {
        var points: [LatencyPoint] = []
        for check in checks.reversed() {
            guard check.success, let ms = check.responseTimeMs else { continue }
            var run = points.last?.run ?? 0
            if let last = points.last, check.checkedAt.timeIntervalSince(last.date) > Double(2 * intervalSecs) { run += 1 }
            points.append(LatencyPoint(date: check.checkedAt, ms: ms, run: run))
        }
        return points
    }

    nonisolated static func points(days: [DayRecord], calendar: Calendar = .current) -> [LatencyPoint] {
        var points: [LatencyPoint] = []
        for day in days {
            guard let average = day.averageMs, let date = calendar.date(ofDayKey: day.day) else { continue }
            var run = points.last?.run ?? 0
            if let last = points.last, calendar.date(byAdding: .day, value: 1, to: last.date) != date { run += 1 }
            points.append(LatencyPoint(date: date, ms: average, p95: day.p95Ms, run: run))
        }
        return points
    }
}
