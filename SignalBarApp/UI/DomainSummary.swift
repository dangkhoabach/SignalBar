import Foundation
import SignalBarCore

/// What the Domains page and the menu bar panel say about all domains at
/// once. Paused and disabled domains are not counted: nobody is watching them.
struct DomainSummary: Equatable {
    var up = 0
    var monitored = 0
    /// Failing at their latest check, in the list's order.
    var down: [TargetOverview] = []
    /// Last checked while this Mac had no network, so nobody knows.
    var macOffline = 0
    /// Average of the latest response of every domain that is up.
    var averageMs: Double?
    var lastCheckedAt: Date?
    /// Watched, but without a first check yet.
    var unchecked: Int { monitored - up - down.count - macOffline }

    init(_ overviews: [TargetOverview] = [], now: Date = Date()) {
        var responses: [Int] = []
        for overview in overviews {
            let status = TargetStatus(overview: overview, now: now)
            guard status != .paused, status != .disabled else { continue }
            monitored += 1
            if status == .up {
                up += 1
                if let ms = overview.latestCheck?.responseTimeMs { responses.append(ms) }
            } else if status == .down {
                down.append(overview)
            } else if status == .macOffline {
                macOffline += 1
            }
            if let checkedAt = overview.latestCheck?.checkedAt {
                lastCheckedAt = max(lastCheckedAt ?? checkedAt, checkedAt)
            }
        }
        averageMs = responses.isEmpty ? nil : Double(responses.reduce(0, +)) / Double(responses.count)
    }

    /// "14 minutes", "3 hours, 5 minutes", "2 days, 4 hours"; `nil` under a minute.
    static func duration(since start: Date, now: Date = Date(), width: Date.ComponentsFormatStyle.Style = .wide, locale: Locale) -> String? {
        let elapsed = now.timeIntervalSince(start)
        guard elapsed >= 60 else { return nil }
        let fields: Set<Date.ComponentsFormatStyle.Field> = elapsed >= 86_400 ? [.day, .hour] : [.hour, .minute]
        var style = Date.ComponentsFormatStyle(style: width, fields: fields)
        style.locale = locale
        return style.format(start..<now)
    }
}

extension CheckFailure {
    /// A stored reason in the in-app language, or as it is when it is not a common one.
    static func describe(_ stored: String) -> String {
        guard let failure = CheckFailure(message: stored) else { return stored }
        return switch failure {
        case .hostNotFound: AppLocale.string("A server with the specified hostname could not be found.")
        case .timedOut: AppLocale.string("The request timed out.")
        case .cannotConnect: AppLocale.string("Could not connect to the server.")
        case .offline: AppLocale.string("The Internet connection appears to be offline.")
        case .connectionLost: AppLocale.string("The network connection was lost.")
        case .secureConnection: AppLocale.string("An SSL error has occurred and a secure connection to the server cannot be made.")
        case .certificateDate: AppLocale.string("The SSL certificate has expired or is not valid yet.")
        case .certificate: AppLocale.string("The SSL certificate is not valid.")
        case .invalidURL: AppLocale.string("Invalid URL")
        case .invalidResponse: AppLocale.string("Invalid response")
        case .missingText: AppLocale.string("Response body did not contain expected text")
        case .status(let expected, let got): AppLocale.string("Expected status \(expected), got \(got)")
        }
    }
}
