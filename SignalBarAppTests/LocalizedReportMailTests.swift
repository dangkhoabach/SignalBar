import Foundation
@testable import SignalBarCore
import Testing
@testable import SignalBar

@Suite struct LocalizedReportMailTests {
    private let english = LocalizedReportMail(fixedLanguage: .en), vietnamese = LocalizedReportMail(fixedLanguage: .vi)
    private let calendar = Calendar.current
    private let end = Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 11, minute: 55))!

    private func domain(_ name: String, down: Int = 0, incidents: Int = 0, brief: Int = 0, watched: Int = 2_000_000) -> ReportSnapshot.Domain {
        .init(name: name, summary: RangeSummary(upSecs: watched - down, downSecs: down, spanSecs: 2_500_000), incidents: incidents, briefFailures: brief)
    }

    private func snapshot(_ domains: [ReportSnapshot.Domain], down: Int = 0) -> ReportSnapshot {
        var total = RangeSummary()
        for domain in domains {
            total.upSecs += domain.summary.upSecs
            total.downSecs += domain.summary.downSecs
            total.spanSecs += domain.summary.spanSecs
        }
        return ReportSnapshot(
            label: "Monthly", start: calendar.date(from: DateComponents(year: 2026, month: 12, day: 1))!, end: end, domains: domains,
            up: domains.count - down, down: down, monitored: domains.count, total: total,
            dayShares: Array(repeating: 0, count: 32), outages: [], expiries: []
        )
    }

    private func outage(_ names: [String], day: Int = 8, secs: Int = 5_520, isOngoing: Bool = false) -> ReportSnapshot.Outage {
        .init(startedAt: calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: 2, minute: 14))!, downSecs: secs, isOngoing: isOngoing, names: names)
    }

    @Test func aReportSaysHowItIsInEitherLanguage() throws {
        var report = snapshot([domain("Shop", down: 5_580, incidents: 1, brief: 1), domain("Blog", down: 5_520, incidents: 1), domain("Docs")])
        report.outages = [outage(["Blog", "Shop"])]
        report.briefFailures = 1

        let mail = english.report(report), summary = try #require(mail.summary)
        #expect(mail.title == "Monthly Report" && mail.language == "en")
        #expect(summary.status == .init(text: "All 3 domains were up when this was sent", tone: .good))
        #expect(summary.value == "99.81%")
        #expect(summary.figures.map(\.value) == ["1", "1 hr 32 min", "80%"])
        #expect(mail.sections.map(\.title) == ["What Happened", "Each Domain, Least Stable First"])
        let happened = try #require(mail.sections.first), domains = try #require(mail.sections.last)
        #expect(happened.rows.map(\.title) == ["Blog, Shop"])
        #expect(happened.note == "There was also 1 brief failure, over before an alert was due. It is no incident, but its time counts as down.")
        #expect(domains.rows.map(\.detail) == ["1 incident · 1 brief failure", "1 incident"])
        #expect(domains.rows.first?.valueDetail == "down for 1 hr 33 min" && domains.rows.first?.share == 1)
        #expect(domains.closing == .init(title: "1 domain was never down", detail: "Docs", value: "100%", tone: .good))

        let other = vietnamese.report(report), vi = try #require(other.summary)
        #expect(other.title == "Báo cáo tháng" && other.language == "vi")
        #expect(vi.status?.text == "Lúc gửi: cả 3 domain đều hoạt động")
        #expect(vi.value == "99,81%")
        #expect(vi.figures.map(\.label) == ["Sự cố", "Lâu nhất", "Theo dõi được"])
        #expect(other.sections.last?.closing?.title == "1 domain không ngừng giây nào")
        #expect(other.notes.first?.hasPrefix("Mac của bạn theo dõi được 80% thời gian.") == true)
    }

    /// Nothing is left in English, the source language, by a missing translation.
    @Test func everyTextIsTranslated() throws {
        var report = snapshot([domain("A", down: 9_000, incidents: 2, brief: 2), domain("B", watched: 0)], down: 1)
        report.outages = [outage(["A", "B"], isOngoing: true), outage(["A"])]
        report.briefFailures = 2
        report.expiries = [
            .init(kind: .domain, day: end, daysLeft: -1, isSoon: true, names: ["A", "B", "C", "D"]), .init(kind: .ssl, day: end, daysLeft: 8, isSoon: true, names: ["A"]),
        ]
        func texts(_ mail: ReportMail) throws -> Set<String> {
            func strings(_ value: Any) -> [String] {
                switch value {
                case let text as String: [text]
                case let list as [Any]: list.flatMap(strings)
                case let fields as [String: Any]: fields.values.flatMap(strings)
                default: []
                }
            }
            return Set(strings(try JSONSerialization.jsonObject(with: JSONEncoder().encode(mail))))
        }
        let neutral: Set = ["A", "B", "A, B", "—", "bad", "good", "warning", "muted", "2", "80%", "40%"]
        for (en, vi) in [(english.report(report), vietnamese.report(report)), (english.test(), vietnamese.test()), (english.report(snapshot([])), vietnamese.report(snapshot([])))] {
            let same = try texts(en).intersection(texts(vi)).subtracting(neutral)
            #expect(same.isEmpty, "\(same)")
        }
    }

    @Test func aDomainThatIsDownAndWhatExpiresStandOut() throws {
        var report = snapshot([domain("Shop", down: 2_460, incidents: 1), domain("Blog")], down: 1)
        report.outages = [outage(["Shop"], isOngoing: true)]
        report.expiries = [
            .init(kind: .domain, day: end, daysLeft: -2, isSoon: true, names: ["Shop"]), .init(kind: .ssl, day: end, daysLeft: 8, isSoon: true, names: ["Shop"]),
            .init(kind: .ssl, day: end, daysLeft: 39, isSoon: false, names: ["A", "B", "C", "D", "E"]),
        ]
        let mail = english.report(report)
        #expect(mail.summary?.status == .init(text: "1 of 2 domains down when this was sent", tone: .bad))
        #expect(mail.sections[0].rows[0].valueDetail == "still going on")
        #expect(mail.sections[1].rows.map(\.tone) == [.bad, .warning, .muted])
        #expect(mail.sections[1].rows.map(\.value) == ["expired", "8 days left", "39 days left"])
        #expect(mail.sections[1].rows[2].detail == "A, B, C and 2 more")
    }

    /// The limits agreed with the relay: one row more, and it refuses the mail.
    @Test func aReportOfManyDomainsStaysWithinItsLimits() throws {
        let name = String(repeating: "Ở đây có một cái tên rất dài ", count: 8)
        var report = snapshot((0..<200).map { domain("\($0) \(name)", down: 9_000 - $0, incidents: 3, brief: 9) } + (0..<30).map { domain("\($0) \(name)") })
        report.outages = (2...28).reversed().map { outage(["A"], day: $0, secs: $0 == 20 ? 90 : 300) } + [outage(report.domains.map(\.name), day: 1)]
        report.expiries = (0..<20).map { .init(kind: .ssl, day: end.addingTimeInterval(Double($0) * 86_400), daysLeft: $0, isSoon: false, names: [name, name, name, name]) }

        let mail = vietnamese.report(report)
        #expect(mail.sections.count <= 5)
        #expect(mail.sections.allSatisfy { $0.rows.count <= 10 && $0.list.count <= 60 })
        // The worst one is the oldest, and the last to be left out.
        #expect(mail.sections[0].rows.last?.title == "Cả 230 domain cùng lúc")
        #expect(mail.sections[0].note?.contains("18 sự cố nhỏ hơn") == true)
        #expect(mail.sections[1].note == "10 ngày hết hạn xa hơn xem trong app.")
        #expect(mail.sections[2].note == "135 domain nữa xem trong app.")
        let rows = mail.sections.flatMap { $0.rows + $0.list + [$0.closing].compactMap { $0 } }
        #expect(rows.allSatisfy { max($0.title.utf16.count, $0.detail?.utf16.count ?? 0) <= 600 })
    }

    @Test func aDayHasNoStripAndNoDomainsIsSaid() {
        var report = snapshot([domain("Shop")])
        report.label = "Daily"
        report.dayShares = [0, 0]
        #expect(english.report(report).summary?.days == nil)
        #expect(english.report(report).sections.first?.text == "No incidents in this period.")
        let empty = english.report(snapshot([]))
        #expect(empty.summary == nil && empty.sections.isEmpty)
        #expect(empty.message?.title == "There are no domains to report on")
    }
}
