import Foundation
import GRDB

/// Periodic tick loop: runs due HTTP/SSL/domain checks, sends alert
/// notifications on state transitions, and handles report/history/system-
/// alert bookkeeping — the native equivalent of `scheduler.rs`.
///
/// Uses a `Task.sleep`-based loop rather than `tokio::time::interval`'s
/// Swift/Foundation equivalent (`Timer`/`DispatchSourceTimer`). Each
/// iteration sleeps a fixed duration *after* finishing its work, so there's
/// nothing to "catch up" on after the process was suspended by system sleep
/// — this is the exact bug the Rust version had (`MissedTickBehavior::Burst`)
/// and fixed by switching to `Delay`; this loop shape doesn't have the
/// failure mode to begin with.
public actor Scheduler {
    public static let tickIntervalSecs: UInt64 = 15
    private static let expiryCheckIntervalSecs = 86_400
    /// Gap between report send attempts while one keeps failing. Half an hour
    /// still lands the report well within its due day, while turning an
    /// all-day outage into dozens of attempts rather than thousands.
    static let reportRetryIntervalSecs: TimeInterval = 1_800
    /// Gap between remote-server resource polls.
    ///
    /// Far longer than the 15-second tick because each poll is a real SSH
    /// session against someone else's machine: five minutes is soon enough to
    /// catch a server filling up, and rare enough that the monitoring is not
    /// itself a load on what it watches.
    static let remoteStatsIntervalSecs: TimeInterval = 300
    /// Remote polls run concurrently, capped like `RemoteBulkExecutor`: an
    /// unreachable server costs a full connect timeout, and in sequence N of
    /// them held the tick — and every HTTP check behind it — for N timeouts.
    static let maxConcurrentRemotePolls = 8

    private let targetRepo: TargetRepository
    private let settingsRepo: SettingsRepository
    private let stateStore: SchedulerStateStore
    private let ledger: UptimeLedger
    private let notifier: NotificationSending
    private let reportSender: ReportSending
    private let webhookSender: AlertWebhookSending
    private let alertText: AlertTextLocalizing
    private let remoteStatsProvider: RemoteStatsProviding?
    private let firewallWatcher: FirewallWatching?
    private let firewallState: FirewallStateRepository

    private var loopTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    /// Guards `tick()` against re-entering while a previous run is suspended
    /// — see the comment on `tick()` itself.
    private var tickInFlight = false
    /// Target IDs with an HTTP check currently in flight - guards against
    /// `checkNow`/`checkAllNow` racing the periodic `tick`'s own
    /// `runHTTPChecks` for the same target. Both call into
    /// `runHTTPChecks(on:)`, which awaits across `HttpChecker.check` and
    /// `storeCheckResult`; without this, two concurrent checks for the same
    /// target could land their `storeCheckResult` writes out of order,
    /// scrambling the failure/slow-streak counters `AlertTransition` relies
    /// on (missed or doubled alerts).
    private var inFlightTargetIds: Set<Int64> = []

    public init(
        dbQueue: DatabaseQueue,
        notifier: NotificationSending,
        reportSender: ReportSending,
        webhookSender: AlertWebhookSending? = nil,
        remoteStatsProvider: RemoteStatsProviding? = nil,
        firewallWatcher: FirewallWatching? = nil,
        alertText: AlertTextLocalizing = EnglishAlertText()
    ) {
        self.targetRepo = TargetRepository(dbQueue: dbQueue)
        self.settingsRepo = SettingsRepository(dbQueue: dbQueue)
        self.stateStore = SchedulerStateStore(dbQueue: dbQueue)
        self.ledger = UptimeLedger(dbQueue: dbQueue)
        self.notifier = notifier
        self.reportSender = reportSender
        self.webhookSender = webhookSender ?? WebhookAlertSender(dbQueue: dbQueue)
        self.remoteStatsProvider = remoteStatsProvider ?? SSHRemoteStatsProvider(dbQueue: dbQueue)
        self.firewallWatcher = firewallWatcher ?? SSHFirewallWatcher(dbQueue: dbQueue)
        self.firewallState = FirewallStateRepository(dbQueue: dbQueue)
        self.alertText = alertText
    }

    public func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.tick()
                try? await Task.sleep(nanoseconds: Self.tickIntervalSecs * 1_000_000_000)
            }
        }
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
        historyTask?.cancel()
    }

    /// Runs one cycle immediately — used both by the periodic loop and by the
    /// app's `NSWorkspace.didWakeNotification` handler (Core has no AppKit
    /// dependency, so it can't observe that notification itself).
    public func tick() async {
        // Actors are reentrant, and this method suspends repeatedly — on HTTP
        // checks, on sending the report, on taking a stats snapshot. The app
        // also calls it a second time from `NSWorkspace.didWakeNotification`,
        // which is exactly when the periodic loop is likely to be mid-tick.
        //
        // Both runs would then clear the same check-then-set gates before
        // either closed them: `lastReportSentPeriod()` before `markReportSent`,
        // `alertFlag()` before `setAlertFlag`. The user got two report emails
        // and a duplicate alert. One guard here covers every such
        // gate inside the cycle, rather than one flag per gate.
        //
        // Skipping is the right answer for a wake-up tick: its job is to stop
        // the loop waiting out the rest of an interval, and a tick already
        // running has that covered.
        guard !tickInFlight else { return }
        tickInFlight = true
        defer { tickInFlight = false }

        do {
            try await runHTTPChecks()
            updateHistory()
            try await runExpiryChecks()
            try await maybeSendReport()
            await checkRemoteServerAlertsIfDue()
            await checkFirewallsIfDue()
        } catch {
            // Best-effort background loop: log and keep ticking next cycle
            // rather than letting one bad read/write kill the scheduler.
            print("Scheduler tick error: \(error)")
        }
    }

    // MARK: - History

    /// Adds the new checks to the uptime history, then deletes what is past
    /// its time. Beside the tick, not in it: the first run after an update
    /// adds up months of checks, and no check should wait for that.
    private func updateHistory() {
        guard historyTask == nil else { return }
        historyTask = Task.detached { [weak self, ledger, stateStore, settingsRepo] in
            do {
                try await ledger.catchUp()
                let settings = try settingsRepo.load()
                try stateStore.cleanupHistoryIfDue(
                    retentionDays: settings.historyRetentionDays, summaryDays: settings.historySummaryDays
                )
            } catch is CancellationError {
            } catch {
                print("Uptime history error: \(error)")
            }
            await self?.historyUpdated()
        }
    }

    private func historyUpdated() { historyTask = nil }

    // MARK: - HTTP checks

    private func runHTTPChecks() async throws {
        let due = try targetRepo.dueForHTTPCheck(isBackOnline: NetworkPath.current.isAvailable())
        guard !due.isEmpty else { return }
        try await runHTTPChecks(on: due)
    }

    /// Runs HTTP checks immediately for specific targets, bypassing the
    /// due-schedule gate — backs the Overview's "Check Now"/"Check All Now".
    public func checkNow(targetIds: [Int64]) async {
        guard !targetIds.isEmpty,
              let targets = try? targetRepo.list().filter({ targetIds.contains($0.id ?? -1) && $0.checkHTTP }),
              !targets.isEmpty
        else { return }
        try? await runHTTPChecks(on: targets)
        updateHistory()
    }

    private func runHTTPChecks(on targets: [Target]) async throws {
        let settings = try settingsRepo.load()

        // Skip any target whose check is already in flight (from tick or a
        // concurrent checkNow) rather than starting a second overlapping one.
        let runnable = targets.filter { !inFlightTargetIds.contains($0.id ?? -1) }
        guard !runnable.isEmpty else { return }
        for target in runnable { inFlightTargetIds.insert(target.id ?? -1) }
        defer { for target in runnable { inFlightTargetIds.remove(target.id ?? -1) } }

        await withTaskGroup(of: (Target, HttpCheckOutcome).self) { group in
            for target in runnable {
                group.addTask {
                    (target, await HttpChecker.check(target: target))
                }
            }
            for await (target, outcome) in group {
                await storeAndNotify(target: target, outcome: outcome, settings: settings)
            }
        }
    }

    func storeAndNotify(target: Target, outcome: HttpCheckOutcome, settings: AppSettings) async {
        guard let targetId = target.id,
              let transition = try? targetRepo.storeCheckResult(targetId: targetId, outcome: outcome, responseTimeAlertThresholdMs: settings.responseTimeAlertThresholdMs),
              !outcome.isMacOffline
        else { return }

        let route = "/targets/\(targetId)"
        switch Self.alert(success: outcome.success, transition: transition, threshold: settings.failureAlertThreshold) {
        case .down:
            await notifyUnlessMuted(targetId, .targetDown(name: target.name, error: outcome.errorMessage), route: route)
        case .backUp:
            await notifyUnlessMuted(targetId, .targetBackUp(name: target.name), route: route)
        case .slow:
            await notifyUnlessMuted(
                targetId,
                .targetSlow(name: target.name, responseMs: outcome.responseTimeMs, thresholdMs: settings.responseTimeAlertThresholdMs),
                route: route
            )
        case .responseTimeNormal:
            await notifyUnlessMuted(targetId, .targetResponseNormal(name: target.name), route: route)
        case nil:
            break
        }
    }

    enum Alert: Equatable {
        case down, backUp, slow, responseTimeNormal
    }

    /// Which alert a check transition warrants, if any.
    ///
    /// Pure and separate from `storeAndNotify` so the branch order can be
    /// tested directly: reproducing "slow but successful" through `tick()`
    /// would need a server that answers slowly on demand.
    static func alert(success: Bool, transition: TargetRepository.AlertTransition, threshold: Int) -> Alert? {
        if !success && transition.newFailures == threshold { return .down }
        if success && transition.previousFailures >= threshold { return .backUp }
        if transition.newSlow == threshold { return .slow }
        // `success` matters here even though `isSlow` is already false on any
        // failed check: without it, a target that was slow for `threshold`
        // checks and then failed outright reported "response time back to
        // normal" at the exact moment it started going down. The real down
        // alert only follows once the failure streak reaches `threshold`.
        if success && !transition.isSlow && transition.previousSlow >= threshold { return .responseTimeNormal }
        return nil
    }

    // MARK: - SSL / domain expiry checks

    private enum ExpiryOutcome {
        case ssl(Target, Date?)
        case domain(Target, Date?)
    }

    private func runExpiryChecks() async throws {
        let sslDue = try targetRepo.dueForSSLCheck(intervalSecs: Self.expiryCheckIntervalSecs)
        let domainDue = try targetRepo.dueForDomainCheck(intervalSecs: Self.expiryCheckIntervalSecs)
        guard !sslDue.isEmpty || !domainDue.isEmpty else { return }
        let settings = try settingsRepo.load()

        await withTaskGroup(of: ExpiryOutcome?.self) { group in
            for target in sslDue {
                group.addTask {
                    guard let host = HostParsing.extractHost(fromURL: target.url) else { return nil }
                    return .ssl(target, await ExpiryChecker.checkSSLExpiry(host: host))
                }
            }
            for target in domainDue {
                group.addTask {
                    guard let host = HostParsing.extractHost(fromURL: target.url) else { return nil }
                    let domain = HostParsing.extractRegistrableDomain(host)
                    return .domain(target, await ExpiryChecker.checkDomainExpiry(domain: domain))
                }
            }
            for await outcome in group {
                switch outcome {
                case .ssl(let target, let expiry):
                    await storeSSLResult(target: target, expiry: expiry, thresholdDays: settings.sslAlertThresholdDays)
                case .domain(let target, let expiry):
                    await storeDomainResult(target: target, expiry: expiry, thresholdDays: settings.domainAlertThresholdDays)
                case nil:
                    break
                }
            }
        }
    }

    private func storeSSLResult(target: Target, expiry: Date?, thresholdDays: Int) async {
        guard let targetId = target.id,
              let transition = try? targetRepo.storeSSLStatus(targetId: targetId, expiryDate: expiry, thresholdDays: thresholdDays)
        else { return }
        if transition.shouldAlert, let days = transition.daysRemaining {
            await notifyUnlessMuted(targetId, .sslExpiring(name: target.name, daysLeft: days), route: "/targets/\(targetId)")
        }
    }

    private func storeDomainResult(target: Target, expiry: Date?, thresholdDays: Int) async {
        guard let targetId = target.id,
              let transition = try? targetRepo.storeDomainStatus(targetId: targetId, expiryDate: expiry, thresholdDays: thresholdDays)
        else { return }
        if transition.shouldAlert, let days = transition.daysRemaining {
            await notifyUnlessMuted(targetId, .domainExpiring(name: target.name, daysLeft: days), route: "/targets/\(targetId)")
        }
    }

    // MARK: - Report / history / system alerts

    private func maybeSendReport() async throws {
        let settings = try settingsRepo.load()
        // The relay only delivers to a verified address, so an unverified
        // (or since-edited) recipient can never produce mail. Stopping here
        // rather than letting the send fail keeps the daily attempt+backoff
        // machinery from running all day against a request that is certain
        // to be rejected.
        guard settings.smtpEnabled,
              !settings.smtpRecipientEmail.isEmpty,
              settings.smtpVerifiedEmail == settings.smtpRecipientEmail
        else { return }

        let period = SchedulerStateStore.reportPeriod(frequency: settings.smtpFrequency, dayOfWeek: settings.smtpDayOfWeek, dayOfMonth: settings.smtpDayOfMonth)
        guard period.isDueToday, try stateStore.lastReportSentPeriod() != period.periodIdentifier else { return }

        // Back off between attempts. Only a *successful* send closes the
        // due-today window, so without this a relay outage meant retrying on
        // every 15-second tick for the rest of the day.
        if let lastAttempt = try stateStore.lastReportAttempt(),
           Date().timeIntervalSince(lastAttempt) < Self.reportRetryIntervalSecs {
            return
        }
        // Recorded before the await, so the next tick sees it even if this
        // send hangs for a while.
        try stateStore.markReportAttempted()

        // The report reads the history: let it take in the latest checks, or,
        // right after an update, all of them.
        await historyTask?.value
        let sent = await reportSender.sendReport(label: period.label, days: period.days)
        try? stateStore.recordReportOutcome(.init(at: Date(), label: period.label, sent: sent))
        guard sent else { return }
        try stateStore.markReportSent(period: period.periodIdentifier)
    }

    /// The single funnel every alert in this type goes through.
    ///
    /// The two destinations are gated separately on purpose: a macOS
    /// notification reaches whoever is at this Mac, a webhook reaches a
    /// channel being watched when nobody is. Turning off the first should
    /// not silence the second, which is the whole reason someone configures
    /// a webhook.
    ///
    /// The webhook is awaited rather than fired and forgotten so a tick
    /// cannot outlive itself in detached work; `WebhookAlertSender` keeps a
    /// short timeout precisely so that wait stays bounded.
    // MARK: - Remote server resource alerts

    /// Polls the servers the user opted into, on its own slower cadence.
    ///
    /// Everything here is skipped unless a threshold is actually set, so the
    /// default install opens no SSH connections it didn't already open: the
    /// feature costs nothing until someone asks for it.
    private func checkRemoteServerAlertsIfDue() async {
        guard let remoteStatsProvider else { return }
        let thresholds = (try? settingsRepo.load()).map {
            RemoteResourceThresholds(
                cpuPercent: $0.remoteCPUAlertThresholdPercent,
                memoryPercent: $0.remoteMemoryAlertThresholdPercent,
                diskPercent: $0.remoteDiskAlertThresholdPercent
            )
        }
        guard let thresholds, !thresholds.allDisabled else { return }

        if let last = try? stateStore.lastRemoteStatsPoll(),
           Date().timeIntervalSince(last) < Self.remoteStatsIntervalSecs {
            return
        }
        guard let servers = try? remoteStatsProvider.monitoredServers(), !servers.isEmpty else { return }
        // Recorded before the polling, not after, so a run that hangs or
        // throws can't turn every tick into another round of SSH attempts —
        // the same reasoning as the report send's attempt marker.
        try? stateStore.markRemoteStatsPolled()

        let readings = await withTaskGroup(of: (Int, RemoteServerStats?).self) { group in
            var next = 0
            func add(_ index: Int) {
                let server = servers[index]
                group.addTask { (index, try? await remoteStatsProvider.stats(for: server)) }
            }
            while next < min(Self.maxConcurrentRemotePolls, servers.count) {
                add(next)
                next += 1
            }
            var collected: [(Int, RemoteServerStats?)] = []
            while let done = await group.next() {
                collected.append(done)
                if next < servers.count {
                    add(next)
                    next += 1
                }
            }
            // Back in the user's order, so alerts for several servers arrive
            // in a stable sequence rather than whichever answered first.
            return collected.sorted { $0.0 < $1.0 }
        }

        for (index, stats) in readings {
            let server = servers[index]
            // One unreachable server must not stop the rest from being
            // checked. Deliberately *not* alerting on the failure itself:
            // this Mac's own network dropping would fire one per server, and
            // "is it up" is what domain monitoring is for.
            guard let id = server.id, let stats else { continue }
            await raiseRemoteAlerts(for: server, id: id, stats: stats, thresholds: thresholds)
        }
    }

    private func raiseRemoteAlerts(
        for server: RemoteServer, id: Int64, stats: RemoteServerStats, thresholds: RemoteResourceThresholds
    ) async {
        let breaching = RemoteResourceAlerts.breaches(in: stats, thresholds: thresholds)

        for resource in RemoteResource.allCases {
            let key = "remote_\(resource.alertFlagName)_alert_active_\(id)"
            let wasActive = (try? stateStore.alertFlag(key)) ?? false
            guard let breach = breaching.first(where: { $0.resource == resource }) else {
                // Clears only on a reading that came back and was under the
                // threshold, so a command that failed to run leaves the alert
                // standing rather than looking like a recovery.
                if wasActive, hasReading(resource, in: stats) {
                    try? stateStore.setAlertFlag(key, false)
                }
                continue
            }
            guard !wasActive else { continue }

            await notifyIfEnabled(
                .remoteResourceHigh(server: server.name, resource: resource,
                                    percent: RemoteResourceAlerts.wholePercent(breach), thresholdPercent: breach.threshold),
                route: "/servers/\(id)"
            )
            try? stateStore.setAlertFlag(key, true)
        }
    }

    // MARK: - Firewall watch

    /// Every few minutes, the servers whose firewall is watched are read
    /// without sudo: an alert when ufw was turned off, or when the rule
    /// files changed since SignalBar last saw them. SignalBar records the
    /// state after its own changes, so only someone else's changes alert.
    private func checkFirewallsIfDue() async {
        guard let firewallWatcher,
              let servers = try? firewallWatcher.watchedServers(), !servers.isEmpty
        else { return }
        if let last = try? stateStore.lastFirewallWatch(),
           Date().timeIntervalSince(last) < Self.remoteStatsIntervalSecs {
            return
        }
        try? stateStore.markFirewallWatched()

        // Only servers the user opted in, so a handful: read them together
        // rather than one connect timeout after another.
        let probes = await withTaskGroup(of: (Int, FirewallProbe?).self) { group in
            for (index, server) in servers.enumerated() {
                group.addTask { (index, try? await firewallWatcher.probe(server)) }
            }
            var collected: [(Int, FirewallProbe?)] = []
            for await done in group { collected.append(done) }
            return collected.sorted { $0.0 < $1.0 }
        }

        for (index, probe) in probes {
            // Unreachable is for domain monitoring to report, as with stats.
            guard let probe, probe.hasUFW, let id = servers[index].id else { continue }
            let previous = try? firewallState.state(serverId: id)
            for alert in FirewallWatch.alerts(previous: previous, probe: probe, server: servers[index].name) {
                await notifyIfEnabled(alert, route: "/servers/\(id)")
            }
            try? firewallState.saveWatch(enabled: probe.enabled, rulesStamp: probe.rulesStamp, serverId: id)
        }
    }

    private func hasReading(_ resource: RemoteResource, in stats: RemoteServerStats) -> Bool {
        switch resource {
        case .cpu: stats.cpu != nil
        case .memory: stats.memory != nil
        case .disk: stats.disk != nil
        }
    }

    /// Called once a domain is unmuted. An outage alert goes out only when
    /// the failures reach the threshold; one that began while the domain was
    /// muted has passed that point, and nothing more would be sent about it.
    public func alertIfStillDown(targetId: Int64) async {
        guard let threshold = try? settingsRepo.load().failureAlertThreshold,
              let outage = try? targetRepo.reportedOutage(id: targetId, threshold: threshold)
        else { return }
        await notifyUnlessMuted(targetId, .targetDown(name: outage.name, error: outage.error), route: "/targets/\(targetId)")
    }

    /// An alert about one domain, kept quiet everywhere while it is muted.
    private func notifyUnlessMuted(_ targetId: Int64, _ message: AlertMessage, route: String?) async {
        guard (try? targetRepo.areAlertsMuted(id: targetId)) != true else { return }
        await notifyIfEnabled(message, route: route)
    }

    private func notifyIfEnabled(_ message: AlertMessage, route: String?) async {
        let (title, body) = alertText.text(for: message)
        if (try? settingsRepo.load().notificationsEnabled) == true {
            await notifier.notify(title: title, body: body, route: route)
        }
        await webhookSender.send(title: title, body: body, route: route)
    }
}
