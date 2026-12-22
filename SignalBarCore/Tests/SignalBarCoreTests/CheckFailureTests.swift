import Foundation
import Testing
@testable import SignalBarCore

struct CheckFailureTests {
    @Test(arguments: [
        (URLError.Code.cannotFindHost, CheckFailure.hostNotFound), (.dnsLookupFailed, .hostNotFound), (.timedOut, .timedOut),
        (.cannotConnectToHost, .cannotConnect), (.notConnectedToInternet, .offline), (.networkConnectionLost, .connectionLost),
        (.secureConnectionFailed, .secureConnection), (.serverCertificateHasBadDate, .certificateDate),
        (.serverCertificateNotYetValid, .certificateDate), (.serverCertificateUntrusted, .certificate),
        (.serverCertificateHasUnknownRoot, .certificate),
    ])
    func commonCodesAreToldApart(code: URLError.Code, expected: CheckFailure) {
        #expect(CheckFailure(URLError(code)) == expected)
        #expect(CheckFailure(message: expected.message) == expected)
    }

    @Test func otherErrorsKeepTheirOwnSentence() {
        #expect(CheckFailure(URLError(.badServerResponse)) == nil)
        #expect(CheckFailure(CancellationError()) == nil)
        #expect(CheckFailure(message: "Something else went wrong") == nil)
        #expect(CheckFailure(message: "") == nil)
    }

    @Test(arguments: [CheckFailure.invalidURL, .invalidResponse, .missingText, .status(expected: 200, got: 503)])
    func ownReasonsAreReadBack(failure: CheckFailure) {
        #expect(!failure.message.isEmpty)
        #expect(CheckFailure(message: failure.message) == failure)
    }

    /// Nothing listens on port 1, so this needs no network.
    @Test func aRefusedConnectionIsStoredAsOne() async {
        let outcome = await HttpChecker.check(target: Target(name: "A", url: "http://127.0.0.1:1"))
        #expect(outcome.errorMessage == CheckFailure.cannotConnect.message)
    }
}
