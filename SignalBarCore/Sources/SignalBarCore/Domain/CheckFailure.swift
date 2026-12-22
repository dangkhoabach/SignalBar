import Foundation

/// The common reasons a check fails, told by error code.
///
/// The history keeps the reason as an English sentence. Most are the ones
/// macOS itself gives, so rows written before this type existed are
/// recognized too, and the app can show either in its own language.
public enum CheckFailure: Equatable, Sendable {
    case hostNotFound, timedOut, cannotConnect, offline, connectionLost
    case secureConnection, certificateDate, certificate
    case invalidURL, invalidResponse, missingText
    case status(expected: Int, got: Int)

    private static let sentences: [(CheckFailure, String)] = [
        (.hostNotFound, "A server with the specified hostname could not be found."),
        (.timedOut, "The request timed out."),
        (.cannotConnect, "Could not connect to the server."),
        (.offline, "The Internet connection appears to be offline."),
        (.connectionLost, "The network connection was lost."),
        (.secureConnection, "An SSL error has occurred and a secure connection to the server cannot be made."),
        (.certificateDate, "The SSL certificate has expired or is not valid yet."),
        (.certificate, "The SSL certificate is not valid."),
        (.invalidURL, "Invalid URL"),
        (.invalidResponse, "Invalid response"),
        (.missingText, "Response body did not contain expected text"),
    ]

    /// `nil` for anything less common: the system's own sentence is kept.
    public init?(_ error: Error) {
        switch (error as? URLError)?.code {
        case .cannotFindHost, .dnsLookupFailed: self = .hostNotFound
        case .timedOut: self = .timedOut
        case .cannotConnectToHost: self = .cannotConnect
        case .notConnectedToInternet: self = .offline
        case .networkConnectionLost: self = .connectionLost
        case .secureConnectionFailed: self = .secureConnection
        case .serverCertificateHasBadDate, .serverCertificateNotYetValid: self = .certificateDate
        case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot: self = .certificate
        default: return nil
        }
    }

    /// Reads back a sentence from the history.
    public init?(message: String) {
        if let known = Self.sentences.first(where: { $0.1 == message }) {
            self = known.0
        } else if let match = message.wholeMatch(of: /Expected status (\d+), got (\d+)/), let expected = Int(match.1), let got = Int(match.2) {
            self = .status(expected: expected, got: got)
        } else {
            return nil
        }
    }

    /// What the history keeps.
    public var message: String {
        if case .status(let expected, let got) = self { return "Expected status \(expected), got \(got)" }
        return Self.sentences.first { $0.0 == self }?.1 ?? ""
    }
}
