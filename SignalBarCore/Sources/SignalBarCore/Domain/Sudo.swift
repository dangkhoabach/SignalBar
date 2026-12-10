import Foundation

/// How a server's `sudo` is reached.
public enum RemoteSudoMode: String, Codable, Sendable, CaseIterable {
    /// `sudo -n`: works where sudoers grants the command without a
    /// password, and fails at once instead of waiting where it doesn't.
    case passwordless = "none"
    /// The sudo password, kept in the Keychain, is written to `sudo -S`'s
    /// standard input when sudo asks for it: never part of a command line,
    /// a file or a log.
    case password
}

public enum SudoError: Error, Equatable, Sendable {
    case passwordMissing
    /// sudo asked again after the stored password was sent. The password is
    /// removed so the next action can't count as another failed attempt.
    case passwordRejected
    /// Writing to a command's input needs Citadel's `withExec`, which is
    /// available from macOS 15.
    case needsNewerMacOS
}

extension SudoError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .passwordMissing:
            "No sudo password is stored for this server. Enter it in the server's settings."
        case .passwordRejected:
            "The server rejected the sudo password. It has been removed: enter it again in the server's settings."
        case .needsNewerMacOS:
            "Sending a sudo password needs macOS 15 or later. Allow the commands without a password in sudoers instead."
        }
    }
}

/// Follows sudo's standard error while a password may be wanted.
///
/// sudo is given a prompt no other program prints. The first time it shows
/// up, the password is sent; a second one means the password was wrong,
/// and the command is abandoned rather than answered again, so a stale
/// password costs one failed attempt instead of three.
struct SudoPromptWatcher {
    static let prompt = "[SignalBar-sudo-prompt]"

    enum Event: Equatable {
        case none, sendPassword, rejected
    }

    private(set) var stderr = Data()
    private var promptsSeen = 0

    mutating func consume(_ chunk: Data) -> Event {
        stderr.append(chunk)
        let count = Self.occurrences(in: stderr)
        defer { promptsSeen = count }
        if count >= 2 { return .rejected }
        if count == 1, promptsSeen == 0 { return .sendPassword }
        return .none
    }

    /// Standard error as the user should see it, without the prompts.
    var visibleStderr: String {
        String(decoding: stderr, as: UTF8.self).replacingOccurrences(of: Self.prompt, with: "")
    }

    private static func occurrences(in data: Data) -> Int {
        let marker = Data(prompt.utf8)
        var count = 0
        var searchRange = data.startIndex..<data.endIndex
        while let found = data.range(of: marker, in: searchRange) {
            count += 1
            searchRange = found.upperBound..<data.endIndex
        }
        return count
    }
}

extension RemoteServerRepository {
    /// Runs `command` as root the way this server is set up for: `sudo -n`,
    /// or `sudo -S` with the stored password.
    func runSudo(_ command: String, on session: any SSHSession, for server: RemoteServer) async throws -> SSHCommandResult {
        let password = server.sudoMode == .password ? try sudoPassword(for: server) : nil
        do {
            return try await session.runSudo(command, password: password)
        } catch SudoError.passwordRejected {
            try? deleteSudoPassword(for: server)
            throw SudoError.passwordRejected
        }
    }
}
