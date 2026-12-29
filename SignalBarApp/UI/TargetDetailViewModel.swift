import SignalBarCore
import Foundation
import Observation

@MainActor
@Observable
final class TargetDetailViewModel {
    private let repo: TargetRepository?
    private(set) var targetId: Int64?
    private var observationTask: Task<Void, Never>?

    var detail: TargetDetail?
    /// The day the History table shows, read from the database when chosen.
    var selectedDay: Date = Calendar.current.startOfDay(for: Date()) {
        didSet {
            guard observationTask != nil, let targetId, selectedDay != oldValue else { return }
            stop()
            start(targetId: targetId)
        }
    }

    init(repo: TargetRepository?) {
        self.repo = repo
    }

    /// Kept live via GRDB's `ValueObservation` (same pattern as
    /// `OverviewViewModel.start()`) instead of a one-shot load, so the
    /// chart/history/uptime stay current for as long as the screen is open
    /// rather than freezing at whatever they were on `.onAppear`.
    func start(targetId: Int64) {
        guard let repo else { return }
        if self.targetId == targetId, observationTask != nil { return }
        stop()
        self.targetId = targetId

        guard let day = Calendar.current.dateInterval(of: .day, for: selectedDay) else { return }

        // Synchronous prefetch so the first frame already has data, same
        // reasoning as OverviewViewModel.start().
        detail = try? repo.detail(targetId: targetId, day: day)

        observationTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await snapshot in repo.observeDetail(targetId: targetId, day: day) {
                    guard !Task.isCancelled else { break }
                    self.detail = snapshot
                }
            } catch {
                // Observation stream failed - leave the last known snapshot in place.
            }
        }
    }

    func stop() {
        observationTask?.cancel()
        observationTask = nil
    }

    /// `detail.history` is `checked_at` DESC (repository convention) — kept
    /// that way for the table, but charts want chronological order.
    var chronologicalHistory: [CheckResult] {
        detail?.history.reversed() ?? []
    }

    /// Computed over exactly the checks the latency chart plots, so the
    /// summary and the picture can't disagree about what window they cover.
    var latencyPercentiles: LatencyPercentiles? {
        LatencyStatistics.percentiles(of: detail?.history ?? [])
    }

    var historyForSelectedDay: [CheckResult] {
        detail?.dayHistory ?? []
    }
}
