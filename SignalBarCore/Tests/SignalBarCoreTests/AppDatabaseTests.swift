import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct AppDatabaseTests {
    @Test func freshDatabaseGetsFullSchema() throws {
        let db = try AppDatabase(inMemory: DatabaseQueue())
        let targets = try TargetRepository(dbQueue: db.dbQueue).list()
        #expect(targets.isEmpty)
    }

    @Test func migratingIsIdempotent() throws {
        let queue = try DatabaseQueue()
        _ = try AppDatabase(inMemory: queue)
        // Running the migrator again against an already-migrated DB must not
        // throw — this is the path a real launch takes every time it opens
        // the (already migrated, in a previous launch) production DB.
        _ = try AppDatabase(inMemory: queue)
    }

    /// Simulates opening a real DB created by the Tauri app (see db.rs) —
    /// pre-dates GRDB entirely, uses the sentinel-date pause representation.
    /// A database of the released version, with domains and checks in it.
    @Test func addingMuteKeepsWhatIsThere() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v7_firewall")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO targets (id, name, url, group_tag, enabled, sort_order) VALUES (1, 'A', 'https://a.example.com', 'Web', 1, 0), (2, 'B', 'https://b.example.com', NULL, 0, 1);
                INSERT INTO check_results (target_id, checked_at, success, response_time_ms) VALUES (1, datetime('now', '-1 hour'), 1, 40), (1, datetime('now'), 0, 0);
                """)
        }

        let app = try AppDatabase(inMemory: queue)

        let repo = TargetRepository(dbQueue: app.dbQueue)
        let overviews = try repo.overview()
        #expect(overviews.map(\.target.name).sorted() == ["A", "B"])
        #expect(overviews.allSatisfy { !$0.target.alertsMuted })
        #expect(overviews.first { $0.target.name == "B" }?.target.enabled == false)
        #expect(try repo.dayTimelines()[1]?.slots.reduce(0) { $0 + $1.checks } == 2)
    }

    /// The history starts empty; adding up what is there is not the migration's work.
    @Test func addingTheUptimeHistoryKeepsWhatIsThere() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v8_targetMute")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO targets (id, name, url) VALUES (1, 'A', 'https://a.example.com');
                INSERT INTO check_results (target_id, checked_at, success, response_time_ms) VALUES (1, datetime('now', '-1 hour'), 1, 40), (1, datetime('now'), 0, 0);
                """)
        }

        _ = try AppDatabase(inMemory: queue)

        for (table, rows) in [("check_results", 2), ("uptime_days", 0), ("incidents", 0), ("uptime_ledger", 0)] {
            #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") } == rows)
        }
    }

    /// Going back to an older version: it must open what the newer one left.
    @Test func aDatabaseOfANewerVersionStillOpens() throws {
        let queue = try DatabaseQueue()
        _ = try AppDatabase(inMemory: queue)
        try queue.write { try $0.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999_later')") }
        let app = try AppDatabase(inMemory: queue)
        #expect(try TargetRepository(dbQueue: app.dbQueue).list().isEmpty)
    }

    @Test func migratesExistingTauriSchema() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE targets (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL,
                    url TEXT NOT NULL,
                    group_tag TEXT,
                    check_interval_secs INTEGER NOT NULL DEFAULT 300,
                    enabled INTEGER NOT NULL DEFAULT 1,
                    check_http INTEGER NOT NULL DEFAULT 1,
                    expected_status INTEGER NOT NULL DEFAULT 200,
                    check_ssl INTEGER NOT NULL DEFAULT 1,
                    check_domain INTEGER NOT NULL DEFAULT 0,
                    custom_path TEXT,
                    expected_body_contains TEXT,
                    last_checked_at TEXT,
                    paused_until TEXT,
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );
                CREATE TABLE check_results (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    target_id INTEGER NOT NULL,
                    checked_at TEXT NOT NULL DEFAULT (datetime('now')),
                    success INTEGER NOT NULL,
                    status_code INTEGER,
                    response_time_ms INTEGER,
                    error_message TEXT
                );
                CREATE TABLE app_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                """)
            // sort_order deliberately omitted, like a pre-`ensure_column` DB.
            try db.execute(
                sql: "INSERT INTO targets (name, url, paused_until) VALUES (?, ?, ?)",
                arguments: ["Indefinitely paused", "https://example.com", "9999-12-31 00:00:00"]
            )
            try db.execute(
                sql: "INSERT INTO targets (name, url, paused_until) VALUES (?, ?, ?)",
                arguments: ["Not paused", "https://example.org", nil as String?]
            )
        }

        let app = try AppDatabase(inMemory: queue)
        let targets = try TargetRepository(dbQueue: app.dbQueue).list()

        let indefinite = try #require(targets.first { $0.name == "Indefinitely paused" })
        #expect(indefinite.pausedIndefinitely)
        #expect(indefinite.pausedUntil == nil)
        #expect(indefinite.isPaused())

        let notPaused = try #require(targets.first { $0.name == "Not paused" })
        #expect(!notPaused.pausedIndefinitely)
        #expect(!notPaused.isPaused())

        // sort_order must have been backfilled from id, and every target must be there.
        #expect(Set(targets.map(\.sortOrder)) == Set(targets.compactMap { $0.id.map(Int.init) }))
    }
}
