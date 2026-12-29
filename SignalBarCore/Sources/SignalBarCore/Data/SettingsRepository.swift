import Foundation
import GRDB

/// The keys of the scheduled cleanup, the temperature and battery alerts (moved to EasyDock in
/// 2.2.1) and the overlay (removed) are no longer read or written but stay in the database:
/// EasyDock imports the cleanup and alert ones from it, read-only.
public struct AppSettings: Equatable, Sendable {
    public var notificationsEnabled: Bool
    public var smtpEnabled: Bool
    public var smtpRecipientEmail: String
    /// The address this install actually proved it can read, as confirmed by
    /// the relay. Kept separately from `smtpRecipientEmail` because the two
    /// drifting apart is the whole failure this guards: edit the recipient
    /// after verifying and, without this, reports would keep arriving at the
    /// old address while the screen showed the new one.
    public var smtpVerifiedEmail: String
    /// "daily" | "weekly" | "monthly"
    public var smtpFrequency: String
    public var smtpDayOfWeek: Int
    public var smtpDayOfMonth: Int
    /// Consecutive HTTP failures before a "target is down" alert fires.
    public var failureAlertThreshold: Int
    /// Response time (ms) a successful check must exceed, for
    /// `failureAlertThreshold` consecutive checks, before a "slow" alert
    /// fires. 0 disables this alert.
    public var responseTimeAlertThresholdMs: Int
    public var sslAlertThresholdDays: Int
    public var domainAlertThresholdDays: Int
    /// How long check_results history is kept before being pruned; 0 = keep forever.
    public var historyRetentionDays: Int
    /// The same for the daily summaries and incidents made from them, which
    /// take a hundredth of the space.
    public var historySummaryDays: Int = 400
    /// Default HTTP re-check interval (seconds) used to pre-fill new targets'
    /// own `checkIntervalSecs` — each target can still override it individually.
    public var httpCheckIntervalSecs: Int
    /// Sends every alert to a Slack/Discord/plain webhook as well as (or
    /// instead of) this Mac's notification centre — independent of
    /// `notificationsEnabled`, since the point is to reach someone who
    /// isn't sitting at this machine.
    public var webhookEnabled: Bool
    public var webhookURL: String
    /// CPU/RAM/disk percentages a monitored remote server must reach before
    /// it alerts; 0 disables that one. Only servers with `monitoringEnabled`
    /// are polled at all.
    public var remoteCPUAlertThresholdPercent: Int
    public var remoteMemoryAlertThresholdPercent: Int
    public var remoteDiskAlertThresholdPercent: Int
    /// Network: scan subnets and poll sources on their schedules. Off until
    /// the user turns it on; a scan they start by hand runs either way.
    public var networkMonitoringEnabled: Bool = false
    public var networkScanOnNetworkChange: Bool = true
    public var networkPauseOnBattery: Bool = false
    public var networkResolveNames: Bool = true
    public var networkAlertNewDevices: Bool = true
    /// Offline and back-online, for devices marked Watch.
    public var networkAlertWatchedDevices: Bool = true
    public var networkAlertConflicts: Bool = true
    public var networkAlertSourceFailures: Bool = true
    /// Network alerts name devices on the LAN, so they reach the webhook
    /// only when asked to, even with the webhook on.
    public var networkWebhookEnabled: Bool = false
    /// Lets a Network alert turn the menu bar icon red, as a down domain does.
    public var networkInMenuBarStatus: Bool = false
    /// Connection: ask Cloudflare (and RIPEstat, for the network's owner)
    /// what this Mac's public address is. Off, none of those services is asked.
    public var connectionPublicLookupEnabled: Bool = true
    public var connectionAlertPublicIPChange: Bool = false
    public var connectionPublicIPInMenuBar: Bool = false
    public static let defaults = AppSettings(
        notificationsEnabled: false,
        smtpEnabled: false,
        smtpRecipientEmail: "",
        smtpVerifiedEmail: "",
        smtpFrequency: "monthly",
        smtpDayOfWeek: 1,
        smtpDayOfMonth: 1,
        failureAlertThreshold: 2,
        responseTimeAlertThresholdMs: 0,
        sslAlertThresholdDays: 14,
        domainAlertThresholdDays: 30,
        historyRetentionDays: 90,
        httpCheckIntervalSecs: 300,
        webhookEnabled: false,
        webhookURL: "",
        remoteCPUAlertThresholdPercent: 0,
        remoteMemoryAlertThresholdPercent: 0,
        remoteDiskAlertThresholdPercent: 0
    )
}

public struct SettingsRepository: Sendable {
    let dbQueue: DatabaseQueue

    public init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
    }

    public func load() throws -> AppSettings {
        try dbQueue.read { db in try Self.load(db) }
    }

    static func load(_ db: Database) throws -> AppSettings {
        let d = AppSettings.defaults
        func int(_ key: String, _ fallback: Int) throws -> Int {
            Int(try AppSettingsStore.get(db, key: key, default: String(fallback))) ?? fallback
        }
        func flag(_ key: String, _ fallback: Bool) throws -> Bool {
            try AppSettingsStore.get(db, key: key, default: fallback ? "1" : "0") == "1"
        }
        return AppSettings(
            notificationsEnabled: try AppSettingsStore.get(db, key: "notifications_enabled", default: "0") == "1",
            smtpEnabled: try AppSettingsStore.get(db, key: "smtp_enabled", default: "0") == "1",
            smtpRecipientEmail: try AppSettingsStore.get(db, key: "smtp_recipient_email", default: d.smtpRecipientEmail),
            smtpVerifiedEmail: try AppSettingsStore.get(db, key: "smtp_verified_email", default: d.smtpVerifiedEmail),
            smtpFrequency: try AppSettingsStore.get(db, key: "smtp_frequency", default: d.smtpFrequency),
            smtpDayOfWeek: try int("smtp_day_of_week", d.smtpDayOfWeek),
            smtpDayOfMonth: try int("smtp_day_of_month", d.smtpDayOfMonth),
            failureAlertThreshold: try int("failure_alert_threshold", d.failureAlertThreshold),
            responseTimeAlertThresholdMs: try int("response_time_alert_threshold_ms", d.responseTimeAlertThresholdMs),
            sslAlertThresholdDays: try int("ssl_alert_threshold_days", d.sslAlertThresholdDays),
            domainAlertThresholdDays: try int("domain_alert_threshold_days", d.domainAlertThresholdDays),
            historyRetentionDays: try int("history_retention_days", d.historyRetentionDays),
            historySummaryDays: try int("history_summary_days", d.historySummaryDays),
            httpCheckIntervalSecs: try int("http_check_interval_secs", d.httpCheckIntervalSecs),
            webhookEnabled: try AppSettingsStore.get(db, key: "webhook_enabled", default: "0") == "1",
            webhookURL: try AppSettingsStore.get(db, key: "webhook_url", default: d.webhookURL),
            remoteCPUAlertThresholdPercent: try int("remote_cpu_alert_threshold_percent", d.remoteCPUAlertThresholdPercent),
            remoteMemoryAlertThresholdPercent: try int("remote_memory_alert_threshold_percent", d.remoteMemoryAlertThresholdPercent),
            remoteDiskAlertThresholdPercent: try int("remote_disk_alert_threshold_percent", d.remoteDiskAlertThresholdPercent),
            networkMonitoringEnabled: try flag("network_monitoring_enabled", d.networkMonitoringEnabled),
            networkScanOnNetworkChange: try flag("network_scan_on_network_change", d.networkScanOnNetworkChange),
            networkPauseOnBattery: try flag("network_pause_on_battery", d.networkPauseOnBattery),
            networkResolveNames: try flag("network_resolve_names", d.networkResolveNames),
            networkAlertNewDevices: try flag("network_alert_new_devices", d.networkAlertNewDevices),
            networkAlertWatchedDevices: try flag("network_alert_watched_devices", d.networkAlertWatchedDevices),
            networkAlertConflicts: try flag("network_alert_conflicts", d.networkAlertConflicts),
            networkAlertSourceFailures: try flag("network_alert_source_failures", d.networkAlertSourceFailures),
            networkWebhookEnabled: try flag("network_webhook_enabled", d.networkWebhookEnabled),
            networkInMenuBarStatus: try flag("network_in_menu_bar_status", d.networkInMenuBarStatus),
            connectionPublicLookupEnabled: try flag("connection_public_lookup_enabled", d.connectionPublicLookupEnabled),
            connectionAlertPublicIPChange: try flag("connection_alert_public_ip_change", d.connectionAlertPublicIPChange),
            connectionPublicIPInMenuBar: try flag("connection_public_ip_in_menu_bar", d.connectionPublicIPInMenuBar)
        )
    }

    public func update(_ settings: AppSettings) throws {
        try dbQueue.write { db in
            try AppSettingsStore.set(db, key: "notifications_enabled", value: settings.notificationsEnabled ? "1" : "0")
            try AppSettingsStore.set(db, key: "smtp_enabled", value: settings.smtpEnabled ? "1" : "0")
            try AppSettingsStore.set(db, key: "smtp_recipient_email", value: settings.smtpRecipientEmail)
            try AppSettingsStore.set(db, key: "smtp_verified_email", value: settings.smtpVerifiedEmail)
            try AppSettingsStore.set(db, key: "smtp_frequency", value: settings.smtpFrequency)
            try AppSettingsStore.set(db, key: "smtp_day_of_week", value: String(settings.smtpDayOfWeek))
            try AppSettingsStore.set(db, key: "smtp_day_of_month", value: String(settings.smtpDayOfMonth))
            try AppSettingsStore.set(db, key: "failure_alert_threshold", value: String(settings.failureAlertThreshold))
            try AppSettingsStore.set(db, key: "response_time_alert_threshold_ms", value: String(settings.responseTimeAlertThresholdMs))
            try AppSettingsStore.set(db, key: "ssl_alert_threshold_days", value: String(settings.sslAlertThresholdDays))
            try AppSettingsStore.set(db, key: "domain_alert_threshold_days", value: String(settings.domainAlertThresholdDays))
            try AppSettingsStore.set(db, key: "history_retention_days", value: String(settings.historyRetentionDays))
            try AppSettingsStore.set(db, key: "history_summary_days", value: String(settings.historySummaryDays))
            try AppSettingsStore.set(db, key: "http_check_interval_secs", value: String(settings.httpCheckIntervalSecs))
            try AppSettingsStore.set(db, key: "webhook_enabled", value: settings.webhookEnabled ? "1" : "0")
            try AppSettingsStore.set(db, key: "webhook_url", value: settings.webhookURL)
            try AppSettingsStore.set(db, key: "remote_cpu_alert_threshold_percent", value: String(settings.remoteCPUAlertThresholdPercent))
            try AppSettingsStore.set(db, key: "remote_memory_alert_threshold_percent", value: String(settings.remoteMemoryAlertThresholdPercent))
            try AppSettingsStore.set(db, key: "remote_disk_alert_threshold_percent", value: String(settings.remoteDiskAlertThresholdPercent))
            let flags: [(String, Bool)] = [
                ("network_monitoring_enabled", settings.networkMonitoringEnabled),
                ("network_scan_on_network_change", settings.networkScanOnNetworkChange),
                ("network_pause_on_battery", settings.networkPauseOnBattery),
                ("network_resolve_names", settings.networkResolveNames),
                ("network_alert_new_devices", settings.networkAlertNewDevices),
                ("network_alert_watched_devices", settings.networkAlertWatchedDevices),
                ("network_alert_conflicts", settings.networkAlertConflicts),
                ("network_alert_source_failures", settings.networkAlertSourceFailures),
                ("network_webhook_enabled", settings.networkWebhookEnabled),
                ("network_in_menu_bar_status", settings.networkInMenuBarStatus),
                ("connection_public_lookup_enabled", settings.connectionPublicLookupEnabled),
                ("connection_alert_public_ip_change", settings.connectionAlertPublicIPChange),
                ("connection_public_ip_in_menu_bar", settings.connectionPublicIPInMenuBar),
            ]
            for (key, value) in flags {
                try AppSettingsStore.set(db, key: key, value: value ? "1" : "0")
            }
        }
    }
}
