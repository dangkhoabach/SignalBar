import Foundation
import GRDB

/// The last firewall state SignalBar saw on a server.
public struct FirewallState: Equatable, Sendable {
    public var enabled: Bool
    public var rulesStamp: String
    /// The rules as the Firewall tab last read them; `nil` until it has.
    public var rules: [FirewallRule]?
    public var checkedAt: Date
}

/// A rule that still lets in an address this Mac no longer has.
public struct FirewallStaleAddressRule: Equatable, Sendable {
    public var serverId: Int64
    public var serverName: String
    public var rule: FirewallRule
}

/// Reads and writes `firewall_state`: what the tab last read, and what the
/// background watch last saw, so a change that SignalBar didn't make can be
/// told apart from one it did.
public struct FirewallStateRepository: Sendable {
    let dbQueue: DatabaseQueue

    public init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
    }

    public func state(serverId: Int64) throws -> FirewallState? {
        try dbQueue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM firewall_state WHERE remote_server_id = ?", arguments: [serverId]) else {
                return nil
            }
            let json: String? = row["rules_json"]
            return FirewallState(
                enabled: row["enabled"],
                rulesStamp: row["rules_stamp"],
                rules: json.flatMap { try? JSONDecoder().decode([FirewallRule].self, from: Data($0.utf8)) },
                checkedAt: row["checked_at"]
            )
        }
    }

    /// After the tab has read the whole firewall, including the rules.
    public func save(_ snapshot: FirewallSnapshot, serverId: Int64) throws {
        let json = String(decoding: try JSONEncoder().encode(snapshot.rules), as: UTF8.self)
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO firewall_state (remote_server_id, enabled, rules_stamp, rules_json, checked_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(remote_server_id) DO UPDATE SET
                    enabled = excluded.enabled, rules_stamp = excluded.rules_stamp,
                    rules_json = excluded.rules_json, checked_at = excluded.checked_at
                """, arguments: [serverId, snapshot.probe.enabled, snapshot.probe.rulesStamp, json, snapshot.readAt])
        }
    }

    /// After the watch has looked without sudo: the rules it couldn't read
    /// are kept as they were.
    public func saveWatch(enabled: Bool, rulesStamp: String, serverId: Int64, at date: Date = Date()) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO firewall_state (remote_server_id, enabled, rules_stamp, rules_json, checked_at)
                VALUES (?, ?, ?, NULL, ?)
                ON CONFLICT(remote_server_id) DO UPDATE SET
                    enabled = excluded.enabled, rules_stamp = excluded.rules_stamp, checked_at = excluded.checked_at
                """, arguments: [serverId, enabled, rulesStamp, date])
        }
    }

    /// Rules, as last read, whose source is exactly `address`.
    public func rules(withSource address: String) throws -> [FirewallStaleAddressRule] {
        guard let canonical = FirewallAddress(address)?.canonical else { return [] }
        let rows = try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT s.remote_server_id, r.name, s.rules_json FROM firewall_state s
                JOIN remote_servers r ON r.id = s.remote_server_id
                WHERE s.rules_json IS NOT NULL ORDER BY r.created_at
                """)
        }
        return rows.flatMap { row -> [FirewallStaleAddressRule] in
            let json: String = row["rules_json"]
            let rules = (try? JSONDecoder().decode([FirewallRule].self, from: Data(json.utf8))) ?? []
            return rules
                .filter { $0.source == canonical }
                .map { FirewallStaleAddressRule(serverId: row["remote_server_id"], serverName: row["name"], rule: $0) }
        }
    }
}
