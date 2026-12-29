import Foundation

public struct HttpCheckOutcome: Sendable, Equatable {
    public let success: Bool
    public let statusCode: Int?
    public let responseTimeMs: Int
    public let errorMessage: String?

    /// Made while this Mac had no network, so it says nothing about the website.
    var isMacOffline: Bool { !success && errorMessage == CheckFailure.offline.message }
}

/// Ports `run_check` from the Rust scheduler: GET the target's URL (optionally
/// appending `customPath`), and succeed only if both the status code and body
/// substring (when configured) match expectations.
public enum HttpChecker {
    private static let timeout: TimeInterval = 10
    /// A single transient network-level blip (timeout/DNS hiccup) shouldn't
    /// count as a full failure on its own - retried once, after a short
    /// delay, before being reported. Only retries network-level failures
    /// (no HTTP response at all); a legitimate wrong-status/wrong-body
    /// response is not retried since it isn't transient.
    private static let retryDelay: UInt64 = 1_000_000_000
    /// How long the retry waits for this Mac's own network. A sleeping Mac
    /// wakes for a few seconds many times a night, and the first check of
    /// each time ran before Wi-Fi was back: every domain looked down at once.
    private static let networkWait: Duration = .seconds(20)

    public static func check(target: Target) async -> HttpCheckOutcome {
        await check(target: target, path: .current, networkWait: networkWait)
    }

    static func check(target: Target, path: NetworkPath, networkWait: Duration) async -> HttpCheckOutcome {
        let first = await performCheck(target: target)
        guard first.statusCode == nil else { return first }
        try? await Task.sleep(nanoseconds: retryDelay)
        await path.waitUntilAvailable(limit: networkWait)
        let second = await performCheck(target: target)
        guard second.statusCode == nil, !second.success, let host = resolvedURL(for: target)?.host?.lowercased() else { return second }
        return HttpCheckOutcome(
            success: false, statusCode: nil, responseTimeMs: second.responseTimeMs,
            errorMessage: reason(second.errorMessage, host: host, hasNetwork: path.isAvailable())
        )
    }

    /// Whether a check that got no answer failed because of this Mac.
    static func reason(_ message: String?, host: String, hasNetwork: Bool) -> String? {
        let isThisMac = host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "::1"
        // Without a network the error can be any of several, a server that was
        // not found among them. None says anything about the website.
        if !hasNetwork, !isThisMac { return CheckFailure.offline.message }
        // With one, macOS says the same of an address on the local network it
        // keeps the app from. That is a real failure, and has to alert.
        if hasNetwork, message == CheckFailure.offline.message, InternalAddress.isInternal(ip: host) || host.hasSuffix(".local") {
            return CheckFailure.cannotConnect.message
        }
        return message
    }

    private static func performCheck(target: Target) async -> HttpCheckOutcome {
        let started = Date()
        guard let url = resolvedURL(for: target) else {
            return HttpCheckOutcome(success: false, statusCode: nil, responseTimeMs: 0, errorMessage: CheckFailure.invalidURL.message)
        }
        if let refusal = await internalTargetRefusal(for: url) {
            return HttpCheckOutcome(success: false, statusCode: nil, responseTimeMs: 0, errorMessage: refusal)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        // Always asked of the server: with the default policy, a page sent
        // with `Cache-Control: max-age` was answered from this Mac's own
        // cache, and a site that had gone down still read as Up.
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = response as? HTTPURLResponse else {
                return HttpCheckOutcome(success: false, statusCode: nil, responseTimeMs: elapsedMs, errorMessage: CheckFailure.invalidResponse.message)
            }

            let statusOk = http.statusCode == target.expectedStatus
            let bodyOk: Bool
            if let needle = target.expectedBodyContains, !needle.isEmpty {
                bodyOk = String(data: data, encoding: .utf8)?.contains(needle) ?? false
            } else {
                bodyOk = true
            }

            let errorMessage: String?
            if statusOk && bodyOk {
                errorMessage = nil
            } else if !statusOk {
                errorMessage = CheckFailure.status(expected: target.expectedStatus, got: http.statusCode).message
            } else {
                errorMessage = CheckFailure.missingText.message
            }

            return HttpCheckOutcome(success: statusOk && bodyOk, statusCode: http.statusCode, responseTimeMs: elapsedMs, errorMessage: errorMessage)
        } catch {
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            return HttpCheckOutcome(success: false, statusCode: nil, responseTimeMs: elapsedMs, errorMessage: CheckFailure(error)?.message ?? error.localizedDescription)
        }
    }

    /// Refuses a hostname that resolves somewhere off the public internet,
    /// with the message the check will report.
    ///
    /// Only hostnames are judged: an address or `localhost` the user typed
    /// themselves is an explicit choice and passes through untouched
    /// (`InternalAddress.isNamedDirectly`). What this stops is a target that
    /// reads as an ordinary website while pointing at the loopback interface,
    /// the LAN, or the cloud metadata endpoint — a shape that only arrives by
    /// accident or by a doctored import file.
    ///
    /// The address is resolved again by `URLSession` a moment later, so a
    /// name that changes answers between the two lookups isn't covered. That
    /// needs pinning the connection to the address checked here, which
    /// `URLSession` gives no way to do; this closes the standing case, not
    /// the racing one.
    static func internalTargetRefusal(for url: URL) async -> String? {
        guard let host = url.host, !InternalAddress.isNamedDirectly(host: host) else { return nil }

        let addresses = await InternalAddress.resolve(host: host)
        guard let internalAddress = addresses.first(where: InternalAddress.isInternal(ip:)) else { return nil }

        return "\(host) resolves to \(internalAddress), an address on your own network rather than the public internet. "
            + "Not checked. If this is deliberate, enter the address itself instead of the hostname."
    }

    static func resolvedURL(for target: Target) -> URL? {
        guard let path = target.customPath, !path.isEmpty else {
            return URL(string: target.url)
        }
        let base = target.url.hasSuffix("/") ? String(target.url.dropLast()) : target.url
        let separator = path.hasPrefix("/") ? "" : "/"
        return URL(string: "\(base)\(separator)\(path)")
    }
}
