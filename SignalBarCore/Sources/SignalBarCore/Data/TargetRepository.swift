import Foundation
import GRDB

public struct NewTargetInput: Sendable {
    public var name: String
    public var url: String
    public var groupTag: String?
    public var checkIntervalSecs: Int
    public var checkHTTP: Bool
    public var expectedStatus: Int
    public var checkSSL: Bool
    public var checkDomain: Bool
    public var customPath: String?
    public var expectedBodyContains: String?

    public init(
        name: String, url: String, groupTag: String? = nil, checkIntervalSecs: Int = 300,
        checkHTTP: Bool = true, expectedStatus: Int = 200, checkSSL: Bool = true, checkDomain: Bool = false,
        customPath: String? = nil, expectedBodyContains: String? = nil
    ) {
        self.name = name
        self.url = url
        self.groupTag = groupTag
        self.checkIntervalSecs = checkIntervalSecs
        self.checkHTTP = checkHTTP
        self.expectedStatus = expectedStatus
        self.checkSSL = checkSSL
        self.checkDomain = checkDomain
        self.customPath = customPath
        self.expectedBodyContains = expectedBodyContains
    }
}

public enum RepositoryError: Error, Equatable, Sendable {
    /// A target with this URL (case/whitespace-insensitive) already exists —
    /// surfaced instead of a raw SQLite constraint error, matching db.rs's
    /// `DUPLICATE_URL_ERROR` friendly message.
    case duplicateURL
}

public struct TargetRepository: Sendable {
    let dbQueue: DatabaseQueue

    public init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
    }

    // MARK: - CRUD

    public func list() throws -> [Target] {
        try dbQueue.read { db in
            try Target.order(sql: "sort_order ASC, created_at ASC").fetchAll(db)
        }
    }

    public func add(_ input: NewTargetInput) throws -> Target {
        let url = HostParsing.normalizeURL(input.url)
        return try dbQueue.write { db in
            var target = Target(
                name: input.name,
                url: url,
                groupTag: HostParsing.resolveGroupTag(explicit: input.groupTag, url: url),
                checkIntervalSecs: input.checkIntervalSecs,
                checkHTTP: input.checkHTTP,
                expectedStatus: input.expectedStatus,
                checkSSL: input.checkSSL,
                checkDomain: input.checkDomain,
                customPath: input.customPath,
                expectedBodyContains: input.expectedBodyContains
            )
            target.sortOrder = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sort_order), 0) + 1 FROM targets") ?? 1
            do {
                try target.insert(db)
            } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
                throw RepositoryError.duplicateURL
            }
            return target
        }
    }

    /// `target` must already carry the fields the caller wants to keep
    /// (typically loaded via `list()`/fetched by id, then mutated) — mirrors
    /// `update_target`'s "whole row" semantics in the Rust version.
    public func update(_ target: Target) throws -> Target {
        var target = target
        target.url = HostParsing.normalizeURL(target.url)
        target.groupTag = HostParsing.resolveGroupTag(explicit: target.groupTag, url: target.url)
        try dbQueue.write { db in
            do {
                try target.update(db)
            } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
                throw RepositoryError.duplicateURL
            }
        }
        return target
    }

    public func delete(id: Int64) throws {
        _ = try dbQueue.write { db in try Target.deleteOne(db, key: id) }
    }

    public func delete(ids: [Int64]) throws {
        try dbQueue.write { db in _ = try Target.deleteAll(db, keys: ids) }
    }

    public func setEnabled(ids: [Int64], enabled: Bool) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE targets SET enabled = ? WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ","))) ",
                arguments: StatementArguments([enabled] + ids)
            )
        }
    }

    // MARK: - Pause / resume

    public func pause(id: Int64, until: Date?) throws {
        try dbQueue.write { db in
            if let until {
                try db.execute(sql: "UPDATE targets SET paused_until = ?, paused_indefinitely = 0 WHERE id = ?", arguments: [until, id])
            } else {
                try db.execute(sql: "UPDATE targets SET paused_until = NULL, paused_indefinitely = 1 WHERE id = ?", arguments: [id])
            }
        }
    }

    public func resume(id: Int64) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE targets SET paused_until = NULL, paused_indefinitely = 0 WHERE id = ?", arguments: [id])
        }
    }

    // MARK: - Mute

    public func setAlertsMuted(id: Int64, muted: Bool) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE targets SET alerts_muted = ? WHERE id = ?", arguments: [muted, id])
        }
    }

    /// Asked when an alert is about to go out, not when its check began:
    /// Mute may have been pressed while the check was running.
    public func areAlertsMuted(id: Int64) throws -> Bool {
        try dbQueue.read { db in
            try Bool.fetchOne(db, sql: "SELECT alerts_muted FROM targets WHERE id = ?", arguments: [id]) ?? false
        }
    }

    /// The name and last error of a watched domain whose failures have
    /// reached `threshold`; `nil` while it is up, paused or turned off, or
    /// while this Mac is offline and can't tell.
    func reportedOutage(id: Int64, threshold: Int) throws -> (name: String, error: String?)? {
        try dbQueue.read { db in
            try Row.fetchOne(
                db,
                sql: """
                    SELECT t.name, (SELECT error_message FROM check_results
                                    WHERE target_id = t.id ORDER BY checked_at DESC, id DESC LIMIT 1) AS error
                    FROM targets t JOIN alert_state a ON a.target_id = t.id
                    WHERE t.id = ? AND a.consecutive_failures >= ?
                    AND t.enabled = 1 AND t.check_http = 1 AND t.paused_indefinitely = 0
                    AND (t.paused_until IS NULL OR t.paused_until <= datetime('now'))
                    """,
                arguments: [id, max(threshold, 1)]
            ).flatMap { row in
                let error: String? = row["error"]
                return error == CheckFailure.offline.message ? nil : (row["name"], error)
            }
        }
    }

    // MARK: - Ordering / grouping

    public func reorder(ids: [Int64]) throws {
        try dbQueue.write { db in
            for (index, id) in ids.enumerated() {
                try db.execute(sql: "UPDATE targets SET sort_order = ? WHERE id = ?", arguments: [index, id])
            }
        }
    }

    public func renameGroup(from oldName: String, to newName: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE targets SET group_tag = ? WHERE group_tag = ?", arguments: [newName, oldName])
            var order = try Self.groupOrder(db)
            order = order.map { $0 == oldName ? newName : $0 }
            try Self.setGroupOrder(db, order)
        }
    }

    public func groupOrder() throws -> [String] {
        try dbQueue.read { db in try Self.groupOrder(db) }
    }

    public func setGroupOrder(_ order: [String]) throws {
        try dbQueue.write { db in try Self.setGroupOrder(db, order) }
    }

    /// Dedupes so data left over from a prior rename bug (or a stale entry
    /// for a group whose targets all moved away) self-heals on read.
    private static func groupOrder(_ db: Database) throws -> [String] {
        let raw = try AppSettingsStore.get(db, key: "group_order", default: "[]")
        let decoded = (try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? []
        var seen = Set<String>()
        return decoded.filter { seen.insert($0).inserted }
    }

    private static func setGroupOrder(_ db: Database, _ order: [String]) throws {
        var seen = Set<String>()
        let deduped = order.filter { seen.insert($0).inserted }
        let json = String(data: try JSONEncoder().encode(deduped), encoding: .utf8)!
        try AppSettingsStore.set(db, key: "group_order", value: json)
    }

    // MARK: - Read models

    public func overview() throws -> [TargetOverview] {
        try dbQueue.read { db in try Self.overview(db) }
    }

    /// `overview()` without the uptime, which is nearly all of its cost: for
    /// the menu bar, which only asks what is up now, every few seconds.
    public func currentStatus() throws -> [TargetOverview] {
        try dbQueue.read { db in try Self.overview(db, withUptime: false) }
    }

    /// Reactive counterpart of `overview()` — emits a fresh snapshot whenever
    /// any table the query touches changes (targets/check_results/ssl_status/
    /// domain_status), instead of the UI having to poll on a timer. Was
    /// written only once there was a real list to bind it to.
    public func observeOverview() -> AsyncValueObservation<[TargetOverview]> {
        ValueObservation
            .tracking { db in try Self.overview(db) }
            .values(in: dbQueue)
    }

    /// Assembles the Overview rows in a fixed number of queries.
    ///
    /// This used to run four queries per target. `observeOverview` re-runs it
    /// on every write to any of the four tables involved, and the scheduler
    /// writes after every single check — so with the Overview open, the cost
    /// was 4×N queries firing continuously and growing with the target list.
    /// Fetching each table once and joining in memory makes it five queries
    /// no matter how many targets there are.
    ///
    /// `internal` rather than `private` only so the query-count test can call
    /// it directly; the app still reaches it through `observeOverview`.
    static func overview(_ db: Database, withUptime: Bool = true) throws -> [TargetOverview] {
        let targets = try Target.order(sql: "sort_order ASC, created_at ASC").fetchAll(db)
        guard !targets.isEmpty else { return [] }

        let latestChecks = try latestCheckByTarget(db)
        // One row per target in both tables (`target_id` is the primary key),
        // but keyed defensively rather than with `uniqueKeysWithValues`, which
        // traps instead of resolving if that ever stops holding.
        let sslStatuses = Dictionary(
            try SslStatus.fetchAll(db).map { ($0.targetId, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let domainStatuses = Dictionary(
            try DomainStatus.fetchAll(db).map { ($0.targetId, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let uptimes = withUptime ? try HistoryRepository.lastDay(db, now: Date()) : [:]

        return targets.map { target in
            let id = target.id
            return TargetOverview(
                target: target,
                latestCheck: id.flatMap { latestChecks[$0] },
                sslStatus: id.flatMap { sslStatuses[$0] },
                domainStatus: id.flatMap { domainStatuses[$0] },
                uptime24hPct: id.flatMap { uptimes[$0] }.flatMap { RangeSummary($0).uptimePercent }
            )
        }
    }

    /// Most recent check per target: one step into `idx_check_results_target_time`
    /// each, however long the history. Of two at the same moment, the one
    /// saved last is the current one.
    private static func latestCheckByTarget(_ db: Database) throws -> [Int64: CheckResult] {
        let rows = try CheckResult.fetchAll(db, sql: """
            SELECT c.* FROM targets t CROSS JOIN check_results c ON c.id = (
                SELECT id FROM check_results WHERE target_id = t.id ORDER BY checked_at DESC, id DESC LIMIT 1
            )
            """)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.targetId, $0) })
    }

    /// The last 24 hours of checks of every target, in slots of
    /// `DayTimeline.slotSecs`. A target with no check in that time has no entry.
    ///
    /// Summed by SQLite in one query. Joined from `targets` so each target's
    /// day is read straight from `idx_check_results_target_time`: filtering
    /// `check_results` by time alone would read the whole history. Checks made
    /// while this Mac was offline are left out, like the time nobody checked.
    public func dayTimelines(now: Date = Date()) throws -> [Int64: DayTimeline] {
        try dbQueue.read { db in try Self.dayTimelines(db, now: now) }
    }

    private static func dayTimelines(_ db: Database, targetId: Int64? = nil, now: Date) throws -> [Int64: DayTimeline] {
        let empty = DayTimeline(endingAt: now)
        let firstSlot = Int(empty.start.timeIntervalSince1970) / DayTimeline.slotSecs
        let rows = try Row.fetchAll(db, sql: """
            SELECT c.target_id AS target_id,
                   CAST(strftime('%s', c.checked_at) AS INTEGER) / \(DayTimeline.slotSecs) AS slot,
                   COUNT(*) AS checks,
                   SUM(c.success = 0) AS failures,
                   AVG(CASE WHEN c.success THEN c.response_time_ms END) AS average_ms
            FROM targets t
            CROSS JOIN check_results c ON c.target_id = t.id AND c.checked_at >= ? AND c.error_message IS NOT ?
            \(targetId == nil ? "" : "WHERE t.id = ?")
            GROUP BY 1, 2
            """, arguments: [empty.start, CheckFailure.offline.message] + (targetId.map { [$0] } ?? []))
        var timelines: [Int64: DayTimeline] = [:]
        for row in rows {
            let index = (row["slot"] as Int) - firstSlot
            guard empty.slots.indices.contains(index) else { continue }
            timelines[row["target_id"], default: empty].slots[index] = CheckSlot(
                checks: row["checks"], failures: row["failures"], averageMs: row["average_ms"]
            )
        }
        return timelines
    }

    /// Since when each of these targets, whose latest check failed, has been
    /// failing. The index gives the last answer without reading further back.
    public func outages(targetIds: [Int64]) throws -> [Int64: Outage] {
        guard !targetIds.isEmpty else { return [:] }
        return try dbQueue.read { db in
            var outages: [Int64: Outage] = [:]
            for id in targetIds {
                let lastAnswer = try Date.fetchOne(db, sql: """
                    SELECT checked_at FROM check_results WHERE target_id = ? AND success = 1
                    ORDER BY checked_at DESC LIMIT 1
                    """, arguments: [id])
                let since = try Date.fetchOne(db, sql: """
                    SELECT checked_at FROM check_results WHERE target_id = ? AND checked_at > ? AND error_message IS NOT ?
                    ORDER BY checked_at ASC LIMIT 1
                    """, arguments: [id, lastAnswer ?? .distantPast, CheckFailure.offline.message])
                if let since { outages[id] = Outage(since: since, lastAnswerAt: lastAnswer) }
            }
            return outages
        }
    }

    /// `day` is the one `TargetDetail.dayHistory` is read for.
    public func detail(targetId: Int64, range: HistoryRange, day: DateInterval, now: Date = Date()) throws -> TargetDetail? {
        try dbQueue.read { db in try Self.detail(db, targetId: targetId, range: range, day: day, now: now) }
    }

    /// Reactive counterpart of `detail(targetId:range:day:)` — same
    /// motivation as `observeOverview()`: without it, `TargetDetailView`
    /// only ever loaded once on `.onAppear` and went stale for as long as
    /// the screen stayed open, even though the scheduler kept writing fresh
    /// check results in the background.
    public func observeDetail(targetId: Int64, range: HistoryRange, day: DateInterval) -> AsyncValueObservation<TargetDetail?> {
        ValueObservation
            .tracking { db in try Self.detail(db, targetId: targetId, range: range, day: day, now: Date()) }
            // A page that is slower than the changes needs only the last one.
            .values(in: dbQueue, bufferingPolicy: .bufferingNewest(1))
    }

    private static func detail(
        _ db: Database, targetId: Int64, range: HistoryRange, day: DateInterval, now: Date
    ) throws -> TargetDetail? {
        guard let target = try Target.fetchOne(db, key: targetId) else { return nil }
        let checks = CheckResult.filter(sql: "target_id = ?", arguments: [targetId]).order(sql: "checked_at DESC")
        let settings = try SettingsRepository.load(db)
        var detail = try TargetDetail(
            target: target,
            sslStatus: SslStatus.fetchOne(db, key: targetId),
            domainStatus: DomainStatus.fetchOne(db, key: targetId),
            history: HistoryRepository.histories(db, range: range, targetId: targetId, now: now)[targetId] ?? TargetHistory(),
            dayHistory: checks.filter(sql: "checked_at >= ? AND checked_at < ?", arguments: [day.start, day.end]).fetchAll(db),
            firstDay: Int.fetchOne(db, sql: "SELECT MIN(day) FROM uptime_days WHERE target_id = ?", arguments: [targetId]),
            alertThreshold: settings.failureAlertThreshold,
            retentionDays: settings.historyRetentionDays,
            building: HistoryRepository.progress(db, now: now)
        )
        if range == .day {
            detail.lastDay = try checks.filter(sql: "checked_at >= ?", arguments: [now.addingTimeInterval(-86_400)]).fetchAll(db)
            detail.timeline = try dayTimelines(db, targetId: targetId, now: now)[targetId] ?? DayTimeline(endingAt: now)
        }
        return detail
    }

    // MARK: - Scheduling

    /// Mirrors `scheduler.rs::tick`'s due-target query. `paused_indefinitely`
    /// is checked explicitly (the old Rust query predates that column and
    /// only checked the sentinel-date `paused_until`, which this schema no
    /// longer sets for indefinite pauses, see the schema cleanup migration).
    ///
    /// `isBackOnline`: there is a network, so a domain last checked without
    /// one is asked again now and not after the rest of its interval. Half a
    /// minute apart, in case macOS goes on calling the Mac offline.
    public func dueForHTTPCheck(isBackOnline: Bool = false) throws -> [Target] {
        try dbQueue.read { db in
            try Target.fetchAll(
                db,
                sql: """
                    SELECT * FROM targets
                    WHERE enabled = 1 AND check_http = 1 AND paused_indefinitely = 0
                    AND (paused_until IS NULL OR paused_until <= datetime('now'))
                    AND (last_checked_at IS NULL
                         OR (julianday('now') - julianday(last_checked_at)) * 86400 >= check_interval_secs
                         OR (?1 AND (julianday('now') - julianday(last_checked_at)) * 86400 >= 30
                             AND (SELECT error_message FROM check_results WHERE target_id = targets.id
                                  ORDER BY checked_at DESC, id DESC LIMIT 1) = ?2))
                    """,
                arguments: [isBackOnline, CheckFailure.offline.message]
            )
        }
    }

    public func dueForSSLCheck(intervalSecs: Int) throws -> [Target] {
        try dbQueue.read { db in
            try Target.fetchAll(
                db,
                sql: """
                    SELECT t.* FROM targets t
                    LEFT JOIN ssl_status s ON s.target_id = t.id
                    WHERE t.enabled = 1 AND t.check_ssl = 1 AND t.paused_indefinitely = 0
                    AND (t.paused_until IS NULL OR t.paused_until <= datetime('now'))
                    AND (s.last_checked IS NULL
                         OR (julianday('now') - julianday(s.last_checked)) * 86400 >= ?)
                    """,
                arguments: [intervalSecs]
            )
        }
    }

    public func dueForDomainCheck(intervalSecs: Int) throws -> [Target] {
        try dbQueue.read { db in
            try Target.fetchAll(
                db,
                sql: """
                    SELECT t.* FROM targets t
                    LEFT JOIN domain_status d ON d.target_id = t.id
                    WHERE t.enabled = 1 AND t.check_domain = 1 AND t.paused_indefinitely = 0
                    AND (t.paused_until IS NULL OR t.paused_until <= datetime('now'))
                    AND (d.last_checked IS NULL
                         OR (julianday('now') - julianday(d.last_checked)) * 86400 >= ?)
                    """,
                arguments: [intervalSecs]
            )
        }
    }

    public struct AlertTransition: Sendable, Equatable {
        public let previousFailures: Int
        public let newFailures: Int
        public let previousSlow: Int
        public let newSlow: Int
        public let isSlow: Bool
    }

    /// Inserts the check result, bumps `last_checked_at`, and updates the
    /// consecutive-failure/slow streaks used to decide alert transitions —
    /// ports `store_result` minus the actual notification call, which the
    /// caller (Scheduler) makes based on the returned transition.
    ///
    /// A check made while this Mac was offline leaves the streaks alone: it is
    /// neither one more failure nor the end of an outage.
    @discardableResult
    public func storeCheckResult(targetId: Int64, outcome: HttpCheckOutcome, responseTimeAlertThresholdMs: Int) throws -> AlertTransition {
        try dbQueue.write { db in
            var result = CheckResult(
                targetId: targetId, success: outcome.success, statusCode: outcome.statusCode,
                responseTimeMs: outcome.responseTimeMs, errorMessage: outcome.errorMessage
            )
            try result.insert(db)
            try db.execute(sql: "UPDATE targets SET last_checked_at = datetime('now') WHERE id = ?", arguments: [targetId])

            let previous = try AlertState.fetchOne(db, key: targetId) ?? AlertState(targetId: targetId)
            if outcome.isMacOffline {
                return AlertTransition(
                    previousFailures: previous.consecutiveFailures, newFailures: previous.consecutiveFailures,
                    previousSlow: previous.consecutiveSlow, newSlow: previous.consecutiveSlow, isSlow: false
                )
            }
            let newFailures = outcome.success ? 0 : previous.consecutiveFailures + 1
            let isSlow = responseTimeAlertThresholdMs > 0 && outcome.success && outcome.responseTimeMs > responseTimeAlertThresholdMs
            let newSlow = isSlow ? previous.consecutiveSlow + 1 : 0

            let state = AlertState(targetId: targetId, consecutiveFailures: newFailures, consecutiveSlow: newSlow)
            try state.save(db)

            return AlertTransition(
                previousFailures: previous.consecutiveFailures, newFailures: newFailures,
                previousSlow: previous.consecutiveSlow, newSlow: newSlow, isSlow: isSlow
            )
        }
    }

    public struct ExpiryTransition: Sendable, Equatable {
        public let daysRemaining: Int?
        public let shouldAlert: Bool
    }

    @discardableResult
    public func storeSSLStatus(targetId: Int64, expiryDate: Date?, thresholdDays: Int) throws -> ExpiryTransition {
        try dbQueue.write { db in
            let previous = try SslStatus.fetchOne(db, key: targetId)
            let daysRemaining = Self.daysUntil(expiryDate)
            let shouldAlert = daysRemaining.map { $0 <= thresholdDays && !Self.alertedToday(previous?.lastAlertSentAt) } ?? false

            let status = SslStatus(
                targetId: targetId, expiryDate: expiryDate, lastChecked: Date(),
                lastAlertSentAt: shouldAlert ? Date() : previous?.lastAlertSentAt
            )
            try status.save(db)
            return ExpiryTransition(daysRemaining: daysRemaining, shouldAlert: shouldAlert)
        }
    }

    @discardableResult
    public func storeDomainStatus(targetId: Int64, expiryDate: Date?, thresholdDays: Int) throws -> ExpiryTransition {
        try dbQueue.write { db in
            let previous = try DomainStatus.fetchOne(db, key: targetId)
            let daysRemaining = Self.daysUntil(expiryDate)
            let shouldAlert = daysRemaining.map { $0 <= thresholdDays && !Self.alertedToday(previous?.lastAlertSentAt) } ?? false

            let status = DomainStatus(
                targetId: targetId, expiryDate: expiryDate, lastChecked: Date(),
                lastAlertSentAt: shouldAlert ? Date() : previous?.lastAlertSentAt
            )
            try status.save(db)
            return ExpiryTransition(daysRemaining: daysRemaining, shouldAlert: shouldAlert)
        }
    }

    private static func daysUntil(_ date: Date?) -> Int? {
        guard let date else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: Date())
        let target = calendar.startOfDay(for: date)
        return calendar.dateComponents([.day], from: today, to: target).day
    }

    private static func alertedToday(_ lastAlertSentAt: Date?) -> Bool {
        guard let lastAlertSentAt else { return false }
        return Calendar(identifier: .gregorian).isDateInToday(lastAlertSentAt)
    }
}
