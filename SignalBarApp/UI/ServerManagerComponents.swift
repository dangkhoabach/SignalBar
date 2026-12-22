import SignalBarCore
import SwiftUI

/// Pieces shared by the Server Manager screens, so the list, the detail
/// header and every tab say "on", "off" or "needs attention" the same way.
/// Only standard controls and materials: the toolbar, buttons and pickers
/// keep the system's own look (Liquid Glass on macOS 26).

/// A small colored capsule with an icon and a word, for a state that must
/// not rely on color alone.
struct StatusPill: View {
    enum Tone {
        case good, warning, bad, neutral, accent

        var color: Color {
            switch self {
            case .good: Theme.good
            case .warning: Theme.warning
            case .bad: Theme.bad
            case .neutral: .secondary
            case .accent: Theme.accent
            }
        }
    }

    let text: Text
    let systemImage: String?
    let tone: Tone

    init(_ key: LocalizedStringKey, systemImage: String? = nil, tone: Tone) {
        self.text = Text(key)
        self.systemImage = systemImage
        self.tone = tone
    }

    init(verbatim: String, systemImage: String? = nil, tone: Tone) {
        self.text = Text(verbatim: verbatim)
        self.systemImage = systemImage
        self.tone = tone
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage).imageScale(.small)
            }
            text.lineLimit(1)
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tone.color.opacity(0.14), in: Capsule())
        .foregroundStyle(tone.color)
        .fixedSize()
    }
}

/// The summary card used across the detail tabs: same chrome as the
/// domain detail page's tiles (icon and title over a value, in a GroupBox).
struct ServerSummaryTile<Footer: View>: View {
    let title: LocalizedStringKey
    let systemImage: String
    let value: Text
    var tone: StatusPill.Tone = .neutral
    @ViewBuilder var footer: Footer

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(title).font(.subheadline.weight(.medium))
                } icon: {
                    Image(systemName: systemImage)
                }
                .foregroundStyle(.secondary)
                value
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tone == .neutral ? Color.primary : tone.color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                footer
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

extension ServerSummaryTile where Footer == EmptyView {
    init(title: LocalizedStringKey, systemImage: String, value: Text, tone: StatusPill.Tone = .neutral) {
        self.init(title: title, systemImage: systemImage, value: value, tone: tone) { EmptyView() }
    }
}

/// Who the server is, and the settings that change what SignalBar may do
/// on it, above every tab of the detail page.
struct ServerDetailHeader: View {
    let server: RemoteServer
    let osName: String?
    let onEdit: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "server.rack")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .background(Theme.well, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "\(server.username)@\(server.host):\(server.port)")
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(1)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        if let osName, !osName.isEmpty {
                            Text(verbatim: osName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        ServerBadges(server: server)
                    }
                    ServerBadges(server: server)
                }
            }
            Spacer(minLength: 8)
            Button("Edit Server…", systemImage: "pencil", action: onEdit)
                .help("Name, address, sign-in, sudo and monitoring")
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }
}

/// The settings that matter at a glance: monitoring, the Firewall tab's
/// access level, sudo, and whether the host key is pinned.
struct ServerBadges: View {
    let server: RemoteServer

    var body: some View {
        HStack(spacing: 4) {
            if server.monitoringEnabled {
                StatusPill("Monitoring", systemImage: "gauge.with.dots.needle.50percent", tone: .accent)
                    .help("CPU, RAM and disk are checked every few minutes")
            }
            switch server.firewallAccess {
            case .off:
                EmptyView()
            case .read:
                StatusPill("Firewall: view", systemImage: "shield", tone: .neutral)
            case .manage:
                StatusPill("Firewall: change", systemImage: "shield.lefthalf.filled", tone: .neutral)
            }
            if server.sudoMode == .password {
                StatusPill("sudo password", systemImage: "key", tone: .neutral)
                    .help("sudo asks this server for a password, stored in Keychain")
            }
            if server.hostKeyFingerprint != nil {
                StatusPill("Key pinned", systemImage: "checkmark.shield", tone: .good)
                    .help("SignalBar refuses this server if its host key ever changes")
            }
        }
    }
}

/// The empty page of a tab, with the action that fills it.
struct ServerEmptyState<Actions: View>: View {
    let title: LocalizedStringKey
    let systemImage: String
    let description: LocalizedStringKey
    @ViewBuilder var actions: Actions

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(description)
        } actions: {
            actions
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// SSH errors in the app's language. Core's messages are English only, and
/// these are the ones every Server Manager screen can run into.
enum ServerErrorText {
    static func message(for error: any Error) -> String {
        guard let error = error as? SSHCommandRunnerError else { return error.localizedDescription }
        switch error {
        case .authenticationFailed:
            return AppLocale.string("The server refused the sign-in. Check the username and the private key or password stored for this server, and that the key is in that user's authorized_keys. Servers with OpenSSH 8.8 or later may refuse RSA keys; an Ed25519 key works everywhere.")
        case .connectionFailed(let reason):
            return AppLocale.string("Couldn't connect to the server (\(reason)). Check the host, port, and that the server is reachable, then try again.")
        case .hostKeyMismatch:
            return AppLocale.string("The server's SSH host key doesn't match the one recorded on your first connection. Refusing to connect — this can mean the server was reinstalled, or a man-in-the-middle attack.")
        case .unsupportedPrivateKeyFormat(let type):
            return AppLocale.string("Unsupported private key format (\(type)). Only Ed25519 and RSA OpenSSH keys are supported.")
        case .timedOut(let seconds):
            return AppLocale.string("The server stopped responding after \(seconds) seconds. The connection was closed — check the server's load and try again.")
        case .commandFailed:
            return error.localizedDescription
        }
    }
}
