import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct HistoryExportTests {
    private static let zone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
    /// 2026-06-10 00:00 there.
    private static let midnight = 1_781_049_600 - 7 * 3_600
    private static let now = Date(timeIntervalSince1970: TimeInterval(midnight + 40_000))
    /// A name that breaks a careless table.
    private static let name = "Cửa hàng \"A\", Hà Nội"

    private let queue: DatabaseQueue
    private let repo: HistoryRepository
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryExportTests-\(UUID().uuidString)")

    /// Twelve days of checks every five minutes: an outage of an hour, a
    /// single failure, one without a connection, and one still going on.
    init() throws {
        queue = try AppDatabase(inMemory: DatabaseQueue()).dbQueue
        repo = HistoryRepository(dbQueue: queue)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO targets (id, name, url, check_interval_secs, created_at, sort_order)
                VALUES (1, ?, 'https://shop.example.com', 300, '2026-01-01 00:00:00.000', 1),
                    (2, 'Other', 'https://other.example.com', 300, '2026-01-01 00:00:00.000', 2)
                """, arguments: [Self.name])
            let first = Self.midnight - 11 * 86_400
            for time in stride(from: first, through: Self.midnight + 39_900, by: 300) {
                let error: String? = switch time - Self.midnight {
                case -200_000 ..< -196_400: "Expected status 200, got 503"
                case -100_000 ..< -99_700: "The request timed out."
                case -50_000 ..< -49_700: CheckFailure.offline.message
                case 39_000...: "Reason with \"quotes\",\nand a second line"
                default: nil
                }
                for target in [1, 2] {
                    try db.execute(sql: """
                        INSERT INTO check_results (target_id, checked_at, success, status_code, response_time_ms, error_message)
                        VALUES (?, strftime('%Y-%m-%d %H:%M:%S.000', ?, 'unixepoch'), ?, ?, ?, ?)
                        """, arguments: [target, time, error == nil, error == nil ? 200 : nil, error == nil ? 100 : nil, error])
                }
            }
        }
        while try UptimeLedger(dbQueue: queue).advance(timeZone: Self.zone) > 0 {}
    }

    private func written(_ export: HistoryExport, _ range: HistoryRange) async throws -> Data {
        let url = folder.appendingPathComponent("history")
        try await repo.export(export, targetId: 1, range: range, to: url, now: Self.now)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Nothing else is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["history"])
        return try Data(contentsOf: url)
    }

    /// Read the way a spreadsheet does, one dictionary for each row.
    private func rows(_ export: HistoryExport, _ range: HistoryRange) async throws -> [[String: String]] {
        let data = try await written(export, range)
        #expect(data.prefix(3) == Data([0xEF, 0xBB, 0xBF]))
        var table: [[String]] = [[]], field = "", isQuoted = false
        var text = Substring(try #require(String(data: data.dropFirst(3), encoding: .utf8)))
        while let character = text.popFirst() {
            switch character {
            case "\"" where isQuoted && text.first == "\"": field.append(text.removeFirst())
            case "\"": isQuoted.toggle()
            case "," where !isQuoted:
                table[table.count - 1].append(field)
                field = ""
            case "\n" where !isQuoted:
                table[table.count - 1].append(field)
                table.append([])
                field = ""
            default: field.append(character)
            }
        }
        #expect(!isQuoted && table.removeLast().isEmpty)
        let header = table.removeFirst()
        return table.map { row in
            #expect(row.count == header.count)
            return Dictionary(uniqueKeysWithValues: zip(header, row))
        }
    }

    private func shown(_ range: HistoryRange) throws -> TargetHistory {
        try #require(try repo.histories(range: range, targetId: 1, now: Self.now)[1])
    }

    @Test func theDaysAddUpToWhatIsShown() async throws {
        let days = try await rows(.days, .week), history = try shown(.week)
        #expect(days.map { $0["date"] } == ["04", "05", "06", "07", "08", "09", "10"].map { "2026-06-\($0)" })
        #expect(days.allSatisfy { $0["domain"] == Self.name })
        func sum(_ column: String) -> Int { days.reduce(0) { $0 + (Int($1[column] ?? "") ?? 0) } }
        #expect(sum("up_seconds") == history.summary.upSecs && sum("down_seconds") == history.summary.downSecs)
        #expect(sum("watched_seconds") == history.summary.upSecs + history.summary.downSecs)
        #expect(sum("checks_while_mac_offline") == 1)
        #expect(days[0]["uptime_percent"] == "100.00" && days[0]["average_ms"] == "100")
    }

    @Test func incidentsAreOldestFirstWithTheirReasons() async throws {
        let incidents = try await rows(.incidents, .week)
        #expect(incidents.count == 3)
        #expect(incidents.map { $0["brief"] } == ["no", "yes", "no"])
        #expect(incidents[0]["reason"] == "Expected status 200, got 503")
        #expect(incidents[0]["length_seconds"] == "3600" && incidents[0]["failed_checks"] == "12")
        // 200,000 seconds before midnight, to the next check, by the clock of that place.
        #expect(incidents[0]["started"] == "2026-06-07T16:30:00+07:00")
        #expect(incidents[2]["ended"] == "" && incidents[2]["length_seconds"] == "")
        #expect(incidents[2]["reason"] == "Reason with \"quotes\",\nand a second line")
    }

    @Test func everyCheckOfTheRangeIsThereOnce() async throws {
        let checks = try await rows(.checks, .week)
        #expect(checks.count == 6 * 288 + 134)
        #expect(checks.first?["time"] == "2026-06-04T00:00:00+07:00")
        #expect(checks.last?["time"] == "2026-06-10T11:05:00+07:00")
        #expect(Set(checks.compactMap { $0["time"] }).count == checks.count)
        #expect(checks.count { $0["result"] == "mac_offline" } == 1)
        #expect(checks.count { $0["result"] == "down" } == 12 + 1 + 4)
        #expect(checks[0]["status_code"] == "200" && checks[0]["response_ms"] == "100")
    }

    /// More checks than are read at a time, several of them in the same second.
    @Test func batchesLoseAndRepeatNothing() async throws {
        try await queue.write { db in
            try db.execute(sql: """
                WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 11999)
                INSERT INTO check_results (target_id, checked_at, success, response_time_ms)
                SELECT 1, strftime('%Y-%m-%d %H:%M:%S.000', ? + i / 7, 'unixepoch'), 1, i FROM n
                """, arguments: [Self.midnight + 100])
        }
        let ours = try await rows(.checks, .day).compactMap { $0["response_ms"].flatMap(Int.init) }.filter { $0 != 100 }
        #expect(ours == (0..<12_000).filter { $0 != 100 })
    }

    @Test(arguments: [HistoryRange.day, .week, .quarter]) func theJSONHasAllOfIt(range: HistoryRange) async throws {
        let data = try await written(.everything, range), history = try shown(range)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["name"] as? String == Self.name && json["address"] as? String == "https://shop.example.com")
        #expect(json["timeZone"] as? String == "Asia/Ho_Chi_Minh")
        #expect(json["to"] as? String == "2026-06-10T11:06:40+07:00")
        let summary = try #require(json["summary"] as? [String: Any])
        #expect(summary["uptimePercent"] as? Double == history.summary.uptimePercent)
        #expect(summary["upSeconds"] as? Int == history.summary.upSecs && summary["downSeconds"] as? Int == history.summary.downSecs)
        #expect(summary["watchedPercent"] as? Int == history.summary.watchedPercent)
        #expect((json["days"] as? [Any])?.count == history.days.count)
        #expect((json["incidents"] as? [Any])?.count == history.incidents.count)
        let checks = try #require(json["checks"] as? [[String: Any]])
        let expected: [HistoryRange: Int] = [.day: 288, .week: 1862, .quarter: 3302]
        #expect(checks.count == expected[range])
        #expect(checks.last?["reason"] as? String == "Reason with \"quotes\",\nand a second line")
    }

    @Test func aFileThatIsThereIsReplacedOnlyByACompleteOne() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.csv")
        try Data("old".utf8).write(to: url)
        await #expect(throws: (any Error).self) { try await repo.export(.days, targetId: 9, range: .week, to: url, now: Self.now) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "old")
        try await repo.export(.days, targetId: 1, range: .week, to: url, now: Self.now)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("2026-06-04"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["history.csv"])
    }

    @Test func daysAreNotOfferedForTheLast24Hours() {
        #expect(HistoryExport.available(for: .day) == [.incidents, .checks, .everything])
        #expect(HistoryExport.available(for: .month) == HistoryExport.allCases)
    }
}
