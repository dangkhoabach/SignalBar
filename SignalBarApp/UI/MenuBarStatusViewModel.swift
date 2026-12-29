import SignalBarCore
import Foundation
import Observation
import SwiftUI

/// Drives the menu bar icon and panel: the domains up/total summary and the
/// domains that are down, from the database, refreshed every 5s via a
/// `Task.sleep` loop (same burst-avoiding shape as the Scheduler) rather
/// than a `Timer`.
///
/// Exposes a `LocalizedStringKey` label (not a pre-formatted `String`) so
/// Xcode's String Catalog extraction can localize it — a `String` handed to
/// `Text(_:)` is shown verbatim with no catalog lookup.
@MainActor
@Observable
final class MenuBarStatusViewModel {
    private static let refreshIntervalSecs: UInt64 = 5

    // Matches `NotificationManager`'s singleton shape: one instance for the
    // app's lifetime, started once from `AppDelegate.applicationDidFinishLaunching`.
    static let shared = MenuBarStatusViewModel(
        targetRepo: AppDatabase.shared.map { TargetRepository(dbQueue: $0.dbQueue) },
        networkRepo: AppDatabase.shared.map { NetworkRepository(dbQueue: $0.dbQueue) },
        settingsRepo: AppDatabase.shared.map { SettingsRepository(dbQueue: $0.dbQueue) }
    )

    private let targetRepo: TargetRepository?
    private let networkRepo: NetworkRepository?
    private let settingsRepo: SettingsRepository?
    private var loopTask: Task<Void, Never>?

    private var domainsUp: Int?
    private var domainsTotal: Int?
    /// Enabled domains whose latest check failed, in the main window's order.
    private(set) var downTargets: [TargetOverview] = []
    private(set) var summary = DomainSummary()
    /// Every watched domain's last 24 hours as one, and since when the ones
    /// that are down have been failing. Only read while the panel is open.
    private(set) var day: DayTimeline?
    private(set) var outages: [Int64: Outage] = [:]

    /// The Network summary line; `nil` until there is a device to count.
    private(set) var network: NetworkRepository.Summary?
    /// Whether Network problems may turn the icon red (Settings › Network).
    private(set) var networkInStatus = false
    /// Whether the panel shows the public IP (Settings › Network).
    private(set) var showsPublicIP = false

    init(targetRepo: TargetRepository?, networkRepo: NetworkRepository? = nil, settingsRepo: SettingsRepository? = nil) {
        self.targetRepo = targetRepo
        self.networkRepo = networkRepo
        self.settingsRepo = settingsRepo
    }

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                self.refresh()
                if StatusBarController.shared.isPanelOpen { self.refreshDay() }
                try? await Task.sleep(nanoseconds: Self.refreshIntervalSecs * 1_000_000_000)
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    func refresh() {
        if let targetRepo, let overview = try? targetRepo.currentStatus() {
            let enabled = overview.filter(\.target.enabled)
            domainsUp = enabled.filter { $0.latestCheck?.success == true }.count
            domainsTotal = enabled.count
            let down = Self.down(in: overview)
            if down != downTargets { downTargets = down }
            let summary = DomainSummary(overview)
            if summary != self.summary { self.summary = summary }
        }
        if let networkRepo, let summary = try? networkRepo.summary(since: Date().addingTimeInterval(-NetworkViewModel.recentWindow)) {
            let shown = summary.devices > 0 ? summary : nil
            if shown != network { network = shown }
        }
        let settings = try? settingsRepo?.load()
        let inStatus = settings?.networkInMenuBarStatus ?? false
        if inStatus != networkInStatus { networkInStatus = inStatus }
        let showsIP = (settings?.connectionPublicLookupEnabled ?? false) && (settings?.connectionPublicIPInMenuBar ?? false)
        if showsIP != showsPublicIP { showsPublicIP = showsIP }
    }

    /// What only the open panel shows; off the main thread, so opening it
    /// never waits for the history.
    func refreshDay() {
        guard let targetRepo else { return }
        let down = downTargets.map(\.id)
        Task {
            let loaded = await Task.detached {
                ((try? targetRepo.dayTimelines()).flatMap { DayTimeline.combined(Array($0.values)) },
                 try? targetRepo.outages(targetIds: down))
            }.value
            if loaded.0 != day { day = loaded.0 }
            if let outages = loaded.1, outages != self.outages { self.outages = outages }
        }
    }

    /// A Network problem worth the red icon: a watched device that left, or
    /// an IP conflict today. Only when the user asked for Network in the icon.
    var hasNetworkProblem: Bool {
        guard networkInStatus, let network else { return false }
        return network.watchedOffline > 0 || network.conflictsRecently > 0
    }

    /// Drives the icon: a domain down, or a Network problem when asked for.
    var showsWarning: Bool { hasDownTargets || hasNetworkProblem }

    /// The domains to list as down: enabled, not paused, and failing at
    /// their latest check.
    nonisolated static func down(in overview: [TargetOverview], now: Date = Date()) -> [TargetOverview] {
        overview.filter { TargetStatus(overview: $0, now: now) == .down }
    }

    var hasTargets: Bool { (domainsTotal ?? 0) > 0 }

    var domainsLabel: LocalizedStringKey {
        guard let domainsUp, let domainsTotal else { return "Domains: —" }
        return "Domains: \(domainsUp)/\(domainsTotal) up"
    }

    /// Drives the menu bar icon's down-state (see `StatusBarController`), so
    /// a problem shows without opening the panel. The same domains the panel
    /// lists: a paused one, or one not checked yet, is not a problem.
    var hasDownTargets: Bool { !downTargets.isEmpty }

    /// The latest checks found this Mac without a network. That is no reason
    /// for a red icon, but the pulse would say that all is well.
    var isMacOffline: Bool { summary.macOffline > 0 }
}
