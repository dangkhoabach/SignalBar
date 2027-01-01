import Foundation
import SignalBarCore

/// The emails in the in-app language. The relay refuses a mail with more rows
/// or longer texts than it expects, and Gmail cuts one over 102 KB, so each
/// list has an end, and what is left out is counted.
struct LocalizedReportMail: ReportMailWriting {
    /// Fixed in tests only: the app reads what is picked when a mail is written.
    var fixedLanguage: AppLocale?

    private static let maxRows = 10, detailedDomains = 5, maxListed = 60

    private var selected: AppLocale { fixedLanguage ?? .selected }
    private var locale: Locale { fixedLanguage?.locale ?? AppLocale.formatLocale }

    var language: String { selected.rawValue }

    func test() -> ReportMail {
        ReportMail(
            language: language, title: string("Test Email"),
            message: .init(title: string("The email arrived"), text: string("SignalBar will send its reports to this mailbox, on the schedule picked in the app.")),
            footer: footer
        )
    }

    func report(_ snapshot: ReportSnapshot) -> ReportMail {
        let title = switch snapshot.label {
        case "Daily": string("Daily Report")
        case "Weekly": string("Weekly Report")
        default: string("Monthly Report")
        }
        let interval = Date.IntervalFormatStyle(locale: locale).day().month(.wide).year()
        var mail = ReportMail(language: language, title: title, subtitle: (snapshot.start..<max(snapshot.end, snapshot.start)).formatted(interval), footer: footer)
        guard !snapshot.domains.isEmpty else {
            mail.message = .init(title: string("There are no domains to report on"), text: string("Add a domain in SignalBar, and its figures will be in the next report."))
            return mail
        }
        mail.summary = summary(snapshot)
        mail.sections = [outages(snapshot), expiries(snapshot), domains(snapshot)].compactMap { $0 }
        if let watched = snapshot.total.watchedPercent, watched < 100 {
            mail.notes = [string("Your Mac was watching \(watched)% of the time. While it sleeps, is off or has no network there are no checks, and that time counts as neither up nor down.")]
        }
        return mail
    }

    // MARK: - Parts

    private func summary(_ snapshot: ReportSnapshot) -> ReportMail.Summary {
        let status: ReportMail.Status? = if snapshot.monitored == 0 {
            nil
        } else if snapshot.down > 0 {
            .init(text: string("\(snapshot.down) of \(snapshot.monitored) domains down when this was sent"), tone: .bad)
        } else if snapshot.up == snapshot.monitored, snapshot.up > 1 {
            .init(text: string("All \(snapshot.up) domains were up when this was sent"), tone: .good)
        } else {
            .init(text: string("\(snapshot.up) of \(snapshot.monitored) domains up when this was sent"), tone: snapshot.up == snapshot.monitored ? .good : .warning)
        }
        // A day or two are no strip.
        let days: ReportMail.Days? = snapshot.dayShares.count < 7 ? nil : .init(
            shares: snapshot.dayShares, from: day(snapshot.start), to: day(snapshot.end), caption: string("Red: a domain was down")
        )
        return .init(
            status: status, value: snapshot.total.uptimePercent.map(percent) ?? "—", caption: string("uptime, all domains together"), days: days,
            figures: [
                .init(label: string("Incidents"), value: snapshot.outages.count.formatted(.number.locale(locale))),
                .init(label: string("Longest"), value: snapshot.outages.map(\.downSecs).max().map(duration) ?? "—"),
                .init(label: string("Time Watched"), value: snapshot.total.watchedPercent.map { "\($0)%" } ?? "—"),
            ]
        )
    }

    private func outages(_ snapshot: ReportSnapshot) -> ReportMail.Section {
        let time = Date.FormatStyle(locale: locale).hour().minute()
        // The ones that hurt most, still in the order of time.
        let shown = Set(snapshot.outages.indices.sorted { impact(snapshot.outages[$0]) > impact(snapshot.outages[$1]) }.prefix(Self.maxRows))
        let rows = snapshot.outages.indices.filter(shown.contains).map { index in
            let outage = snapshot.outages[index]
            let isAll = outage.names.count > 1 && outage.names.count == snapshot.domains.count
            return ReportMail.Row(
                title: isAll ? string("All \(outage.names.count) domains at once") : names(outage.names),
                detail: "\(day(outage.startedAt)) · \(outage.startedAt.formatted(time))", value: duration(outage.downSecs),
                valueDetail: outage.isOngoing ? string("still going on") : nil, tone: .bad
            )
        }
        var notes: [String] = []
        if snapshot.outages.count > rows.count { notes.append(string("\(snapshot.outages.count - rows.count) smaller incidents are in the app.")) }
        if snapshot.briefFailures > 0 {
            notes.append(string("There were also \(snapshot.briefFailures) brief failures, over before an alert was due. They are no incidents, but their time counts as down."))
        }
        return .init(
            title: string("What Happened"), text: rows.isEmpty ? string("No incidents in this period.") : nil,
            rows: rows, note: notes.isEmpty ? nil : notes.joined(separator: " ")
        )
    }

    private func impact(_ outage: ReportSnapshot.Outage) -> Int {
        outage.isOngoing ? .max : outage.downSecs * outage.names.count
    }

    private func expiries(_ snapshot: ReportSnapshot) -> ReportMail.Section? {
        guard !snapshot.expiries.isEmpty else { return nil }
        let date = Date.FormatStyle(locale: locale).day().month().year()
        let rows = snapshot.expiries.prefix(Self.maxRows).map { expiry in
            let kind = switch expiry.kind {
            case .ssl: "SSL"
            case .domain: string("Domain")
            }
            return ReportMail.Row(
                title: "\(kind) · \(expiry.day.formatted(date))", detail: names(expiry.names),
                value: expiry.daysLeft < 0 ? string("expired") : string("\(expiry.daysLeft) days left"),
                tone: expiry.daysLeft < 0 ? .bad : expiry.isSoon ? .warning : .muted
            )
        }
        let later = snapshot.expiries.count - rows.count
        return .init(title: string("Expiring Next"), rows: rows, note: later > 0 ? string("\(later) later dates are in the app.") : nil)
    }

    private func domains(_ snapshot: ReportSnapshot) -> ReportMail.Section {
        let perfect = snapshot.domains.filter { $0.summary.uptimePercent == 100 }
        let others = snapshot.domains.filter { $0.summary.uptimePercent != 100 }
        // A short list needs no second part.
        let detailed = others.count <= Self.detailedDomains + 3 ? others.count : Self.detailedDomains
        let longest = max(others.map(\.summary.downSecs).max() ?? 0, 1)
        let rows = others.prefix(detailed).map { domain in
            guard let uptime = domain.summary.uptimePercent else {
                return ReportMail.Row(title: clipped(domain.name), detail: string("No checks in this period."), value: "—", tone: .muted)
            }
            let counts = [
                domain.incidents > 0 ? string("\(domain.incidents) incidents") : nil,
                domain.briefFailures > 0 ? string("\(domain.briefFailures) brief failures") : nil,
            ].compactMap { $0 }
            return ReportMail.Row(
                title: clipped(domain.name), detail: counts.isEmpty ? nil : counts.joined(separator: " · "), value: percent(uptime),
                valueDetail: string("down for \(duration(domain.summary.downSecs))"), share: Double(domain.summary.downSecs) / Double(longest)
            )
        }
        let rest = others.dropFirst(detailed)
        let list = rest.prefix(Self.maxListed).map { domain in
            ReportMail.Row(
                title: clipped(domain.name),
                detail: domain.summary.uptimePercent == nil ? string("No checks") : string("down for \(duration(domain.summary.downSecs))"),
                value: domain.summary.uptimePercent.map(percent) ?? "—"
            )
        }
        return .init(
            title: string("Each Domain, Least Stable First"), rows: rows, listTitle: list.isEmpty ? nil : string("The Others"), list: list,
            closing: perfect.isEmpty ? nil : .init(
                title: string("\(perfect.count) domains were never down"), detail: names(perfect.map(\.name), max: 8), value: percent(100), tone: .good
            ),
            note: rest.count > list.count ? string("\(rest.count - list.count) more domains are in the app.") : nil
        )
    }

    private var footer: [String] {
        [string("Sent by SignalBar on your Mac."), string("Change the schedule or turn it off: Settings › Email Reports")]
    }

    // MARK: - Words

    private func string(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = selected.locale
        return String(localized: resource)
    }

    private func percent(_ value: Double) -> String { UptimeText.percent(value, locale: locale) }
    private func duration(_ secs: Int) -> String { UptimeText.duration(secs, locale: locale) }
    private func day(_ date: Date) -> String { date.formatted(Date.FormatStyle(locale: locale).day().month()) }

    private func names(_ names: [String], max: Int = 3) -> String {
        let shown = names.prefix(max).map(clipped).joined(separator: ", ")
        return names.count > max ? string("\(shown) and \(names.count - max) more") : shown
    }

    private func clipped(_ name: String) -> String {
        guard name.utf16.count > 60 else { return name }
        var short = name
        while short.utf16.count > 59 { short.removeLast() }
        return short + "…"
    }
}
