import Foundation
import Network
import Testing
@testable import SignalBarCore

@Suite struct HttpCheckerTests {
    private func target(url: String, expectedStatus: Int = 200, customPath: String? = nil, expectedBodyContains: String? = nil) -> Target {
        Target(name: "T", url: url, expectedStatus: expectedStatus, customPath: customPath, expectedBodyContains: expectedBodyContains)
    }

    @Test func succeedsOnExpectedStatusAndBody() async {
        let outcome = await HttpChecker.check(target: target(url: "https://example.com", expectedBodyContains: "Example Domain"))
        #expect(outcome.success)
        #expect(outcome.statusCode == 200)
        #expect(outcome.errorMessage == nil)
    }

    @Test func failsWhenStatusMismatches() async {
        let outcome = await HttpChecker.check(target: target(url: "https://example.com", expectedStatus: 404))
        #expect(!outcome.success)
        #expect(outcome.statusCode == 200)
        #expect(outcome.errorMessage?.contains("Expected status 404") == true)
    }

    @Test func failsWhenBodyDoesNotContainExpectedText() async {
        let outcome = await HttpChecker.check(target: target(url: "https://example.com", expectedBodyContains: "text that will never appear"))
        #expect(!outcome.success)
        #expect(outcome.errorMessage == "Response body did not contain expected text")
    }

    @Test func failsGracefullyOnUnresolvableHost() async {
        let outcome = await HttpChecker.check(target: target(url: "https://this-host-does-not-exist.invalid"))
        #expect(!outcome.success)
        #expect(outcome.statusCode == nil)
        #expect(outcome.errorMessage != nil)
    }

    // MARK: - Without a network

    private static let noNetwork = NetworkPath { false }

    @Test func aFailureWithoutANetworkSaysNothingAboutTheWebsite() async {
        let target = target(url: "https://this-host-does-not-exist.invalid")
        let offline = await HttpChecker.check(target: target, path: Self.noNetwork, networkWait: .zero)
        #expect(offline.errorMessage == CheckFailure.offline.message)
        #expect(offline.statusCode == nil && !offline.success)
        let online = await HttpChecker.check(target: target, path: NetworkPath { true }, networkWait: .zero)
        #expect(online.errorMessage != CheckFailure.offline.message)
    }

    /// This Mac answers for itself, with or without a network, and an address
    /// that is not one is wrong either way.
    @Test(arguments: ["http://127.0.0.1:1/", "http://localhost:1/", "http://[::1]:1/", ""])
    func whatNeedsNoNetworkKeepsItsOwnReason(url: String) async {
        let outcome = await HttpChecker.check(target: target(url: url), path: Self.noNetwork, networkWait: .zero)
        #expect(!outcome.success)
        #expect(outcome.errorMessage != CheckFailure.offline.message)
    }

    /// macOS calls the Mac offline too when it keeps the app from the local
    /// network. With a network that is a failure like any other.
    @Test(arguments: [
        ("www.example.com", false, CheckFailure.timedOut, CheckFailure.offline),
        ("192.168.0.10", false, .cannotConnect, .offline),
        ("localhost", false, .cannotConnect, .cannotConnect),
        ("192.168.0.10", true, .offline, .cannotConnect),
        ("nas.local", true, .offline, .cannotConnect),
        ("www.example.com", true, .offline, .offline),
        ("www.example.com", true, .timedOut, .timedOut),
    ])
    func whoseFaultItIs(host: String, hasNetwork: Bool, given: CheckFailure, expected: CheckFailure) {
        #expect(HttpChecker.reason(given.message, host: host, hasNetwork: hasNetwork) == expected.message)
    }

    /// As on waking: the first try comes before the network, the second after.
    @Test func theSecondTryWaitsForTheNetwork() async throws {
        let server = try CountingServer()
        let port = try await server.start()
        let start = ContinuousClock.now
        let path = NetworkPath { ContinuousClock.now - start > .seconds(2) }
        let refused = await HttpChecker.check(target: target(url: "http://127.0.0.1:1/"), path: path, networkWait: .seconds(20))
        #expect(!refused.success)
        #expect((2.0..<15).contains((ContinuousClock.now - start) / .seconds(1)))

        // A check that succeeds never asks about the network.
        let answered = ContinuousClock.now
        #expect(await HttpChecker.check(target: target(url: "http://127.0.0.1:\(port)/"), path: Self.noNetwork, networkWait: .seconds(20)).success)
        #expect(ContinuousClock.now - answered < .seconds(10))
    }

    @Test func theWaitForTheNetworkEnds() async {
        let start = ContinuousClock.now
        await Self.noNetwork.waitUntilAvailable(limit: .milliseconds(300))
        #expect((0.3..<10).contains((ContinuousClock.now - start) / .seconds(1)))
    }

    @Test func resolvesURLWithCustomPath() {
        let a = HttpChecker.resolvedURL(for: target(url: "https://example.com", customPath: "/status/200"))
        let b = HttpChecker.resolvedURL(for: target(url: "https://example.com/", customPath: "status/200"))
        #expect(a?.absoluteString == "https://example.com/status/200")
        #expect(b?.absoluteString == "https://example.com/status/200")
    }

    @Test func resolvesURLWithoutCustomPath() {
        let url = HttpChecker.resolvedURL(for: target(url: "https://example.com"))
        #expect(url?.absoluteString == "https://example.com")
    }

    /// A page the server allows to be kept for an hour is still asked for
    /// again by every check.
    @Test func asksTheServerEveryTimeEvenForACacheablePage() async throws {
        let server = try CountingServer()
        let target = target(url: "http://127.0.0.1:\(try await server.start())/")

        let first = await HttpChecker.check(target: target)
        let second = await HttpChecker.check(target: target)

        #expect(first.success && second.success)
        #expect(server.requests == 2)
    }
}

/// Answers every request on a port of its own with a page that may be cached
/// for an hour, and counts them.
private final class CountingServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "CountingServer")
    private var count = 0

    init() throws { listener = try NWListener(using: .tcp, on: .any) }
    deinit { listener.cancel() }

    var requests: Int { queue.sync { count } }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                self.count += 1
                let answer = "HTTP/1.1 200 OK\r\nDate: \(Self.httpDate())\r\nCache-Control: max-age=3600\r\n"
                    + "Content-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private static func httpDate() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: Date())
    }
}
