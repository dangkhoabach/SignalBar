import Foundation
import GRDB
import Testing
@testable import SignalBarCore
@testable import SignalBar

/// Skeletons stand for content being read, never for content already shown
/// and never for a read that ended without any.
@MainActor
@Suite struct RemoteServerDetailViewModelTests {
    /// A server whose every command waits until the test lets it answer.
    private final class HeldSession: SSHSession, @unchecked Sendable {
        let hostKeyFingerprint = "abc123"
        private let lock = NSLock()
        private var answers: [Result<String, any Error>] = []

        func answer(_ result: Result<String, any Error>) { lock.withLock { answers.append(result) } }

        private func next() async throws -> String {
            while true {
                if let answer = lock.withLock({ answers.isEmpty ? nil : answers.removeFirst() }) { return try answer.get() }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func run(_ command: String) async throws -> SSHCommandResult {
            SSHCommandResult(exitCode: 0, stdout: try await next(), stderr: "")
        }

        func runSudo(_ command: String, password: Data?) async throws -> SSHCommandResult { try await run(command) }
        func readFile(_ path: String) async throws -> String { try await next() }
        func writeFile(_ path: String, content: String) async throws {}
        func close() async throws {}
    }

    private struct OnePassword: KeychainStoring {
        func set(ref: String, kind: KeychainSecretKind, data: Data) throws {}
        func delete(ref: String, kind: KeychainSecretKind) throws {}
        func deleteAll(ref: String) throws {}
        func readForStatusCheck(ref: String, kind: KeychainSecretKind) throws -> Data { Data("s3cr3t".utf8) }
        func readForMutatingAction(ref: String, kind: KeychainSecretKind) throws -> Data { Data("s3cr3t".utf8) }
    }

    private func makeViewModel() throws -> (RemoteServerDetailViewModel, HeldSession) {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: OnePassword())
        let server = try repo.addWithoutCredential(name: "Web", host: "192.0.2.10", username: "deploy", authMethod: .password)
        try repo.addAllowlistEntry(serverId: server.id!, kind: .logPath, value: "/var/log/a.log")
        try repo.addAllowlistEntry(serverId: server.id!, kind: .logPath, value: "/var/log/b.log")
        let session = HeldSession()
        let viewModel = RemoteServerDetailViewModel(repo: repo, executor: RemoteCommandExecutor(repo: repo) { _, _ in session })
        viewModel.load(serverId: server.id!)
        return (viewModel, session)
    }

    private func idle(_ viewModel: RemoteServerDetailViewModel) async throws {
        for _ in 0..<400 where !viewModel.runningKeys.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(viewModel.runningKeys.isEmpty)
    }

    @Test func onlyTheFirstReadOfALogIsLoading() async throws {
        let (viewModel, session) = try makeViewModel()
        #expect(!viewModel.isReadingLog)

        viewModel.selectLogPath("/var/log/a.log")
        #expect(viewModel.isReadingLog)
        session.answer(.success("one"))
        try await idle(viewModel)
        #expect(!viewModel.isReadingLog && viewModel.logOutput == "one")

        // Read again: its lines stay until the new ones arrive.
        viewModel.refreshLog()
        #expect(!viewModel.isReadingLog && viewModel.logOutput == "one")
        session.answer(.success("two"))
        try await idle(viewModel)
        #expect(viewModel.logOutput == "two")

        // Another file: the first one's lines are not shown as its own.
        viewModel.selectLogPath("/var/log/b.log")
        #expect(viewModel.isReadingLog && viewModel.logOutput == nil)
        session.answer(.success(""))
        try await idle(viewModel)
        // An empty file is an answer.
        #expect(!viewModel.isReadingLog && viewModel.logOutput == "")
    }

    @Test func aFailedReadEndsTheLoading() async throws {
        let (viewModel, session) = try makeViewModel()
        viewModel.selectLogPath("/var/log/a.log")
        session.answer(.failure(CocoaError(.fileReadUnknown)))
        try await idle(viewModel)
        #expect(!viewModel.isReadingLog)
        #expect(viewModel.errorMessage != nil)
    }

    @Test func aDeletedServerIsMissingRatherThanLoading() throws {
        let (viewModel, _) = try makeViewModel()
        #expect(!viewModel.isMissing)
        viewModel.load(serverId: 999)
        #expect(viewModel.isMissing && viewModel.server == nil)
    }
}
