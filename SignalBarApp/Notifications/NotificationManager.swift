import AppKit
import SignalBarCore
import UserNotifications

/// Native `UNUserNotificationCenter` notifications with click-through
/// support — replaces `notification.rs`'s `notify-rust` + dedicated-OS-thread
/// workaround (that existed only to get a click callback out of the legacy
/// NSUserNotificationCenter backend; `UNUserNotificationCenter`'s delegate
/// gives that natively).
///
/// `@MainActor`-isolated because everything it touches after a click
/// (`NSApp`, windows, `onRouteSelected`) must run on the main thread; the two
/// `UNUserNotificationCenterDelegate` methods are `nonisolated` because the
/// system calls them on an arbitrary thread (a hard requirement of the
/// `@objc` delegate protocol), and immediately hop back via `Task { @MainActor
/// in ... }` — extracting only the `Sendable` primitives (action identifier,
/// route string) first, the same "avoid `sending` data-race errors" pattern
/// first hit in a proof of concept's `NotificationManager`.
@MainActor
public final class NotificationManager: NSObject, NotificationSending, @unchecked Sendable {
    public static let shared = NotificationManager()

    /// Set by whatever wires up real navigation. Until
    /// then, a click-through still brings the app forward — it just has
    /// nowhere in-app to navigate to yet.
    public var onRouteSelected: ((String) -> Void)?

    // `nonisolated`: read from the two nonisolated delegate methods below,
    // which the system calls off the main actor.
    nonisolated private static let categoryIdentifier = "DKB_MONITOR_ALERT"
    nonisolated private static let viewDetailsActionIdentifier = "VIEW_DETAILS"
    nonisolated private static let routeUserInfoKey = "route"

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        registerCategory()
    }

    private func registerCategory() {
        let viewDetails = UNNotificationAction(identifier: Self.viewDetailsActionIdentifier, title: String(localized: "View Details"), options: [.foreground])
        let category = UNNotificationCategory(identifier: Self.categoryIdentifier, actions: [viewDetails], intentIdentifiers: [], options: [])
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    /// The real, current permission state — the old app's limitation being
    /// fixed here was that it always reported
    /// "Granted" regardless of what the user actually chose.
    public func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Only call this at the moment the user actually opts in (flipping the
    /// Settings toggle), never at app launch, so the permission
    /// prompt has context instead of appearing out of nowhere.
    @discardableResult
    public func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    public func notify(title: String, body: String, route: String?) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = Self.categoryIdentifier
        if let route {
            content.userInfo = [Self.routeUserInfoKey: route]
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// Deep-links to System Settings' Notifications pane, for a "Manage in
    /// System Settings" affordance next to the in-app toggle.
    public static func openSystemNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") else { return }
        NSWorkspace.shared.open(url)
    }
}

extension NotificationManager: UNUserNotificationCenterDelegate {
    /// Shows the banner even while the app is frontmost — otherwise
    /// foreground-delivered notifications are silently suppressed by default.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionIdentifier = response.actionIdentifier
        let route = response.notification.request.content.userInfo[NotificationManager.routeUserInfoKey] as? String

        guard actionIdentifier == UNNotificationDefaultActionIdentifier || actionIdentifier == NotificationManager.viewDetailsActionIdentifier else {
            completionHandler()
            return
        }

        Task { @MainActor in
            WindowPresenter.showMainWindow()
            if let route {
                NotificationManager.shared.onRouteSelected?(route)
            }
        }
        completionHandler()
    }
}

/// The scheduler's alerts in the language picked in Settings, for both the
/// notification and the webhook post. Core only knows the English text.
struct LocalizedAlertText: AlertTextLocalizing {
    func text(for message: AlertMessage) -> (title: String, body: String) {
        // English is the source language and has no table of its own.
        guard AppLocale.selected != .en else { return EnglishAlertText().text(for: message) }
        let bundle = AppLocale.bundle
        switch message {
        case .targetDown(let name, let error):
            return (String(localized: "\(name) is down", bundle: bundle),
                    error.map(CheckFailure.describe) ?? String(localized: "The health check failed", bundle: bundle))
        case .targetBackUp(let name):
            return (String(localized: "\(name) is back up", bundle: bundle),
                    String(localized: "The health check passed", bundle: bundle))
        case .targetSlow(let name, let responseMs, let thresholdMs):
            return (String(localized: "\(name) is responding slowly", bundle: bundle),
                    String(localized: "\(responseMs)ms (threshold \(thresholdMs)ms)", bundle: bundle))
        case .targetResponseNormal(let name):
            return (String(localized: "\(name) is responding normally again", bundle: bundle),
                    String(localized: "The response time is back to normal", bundle: bundle))
        case .sslExpiring(let name, let daysLeft):
            return (String(localized: "SSL certificate expires soon: \(name)", bundle: bundle),
                    String(localized: "\(daysLeft) days left", bundle: bundle))
        case .domainExpiring(let name, let daysLeft):
            return (String(localized: "Domain expires soon: \(name)", bundle: bundle),
                    String(localized: "\(daysLeft) days left", bundle: bundle))
        case .remoteResourceHigh(let server, let resource, let percent, let thresholdPercent):
            let label = resource == .disk ? String(localized: "Disk", bundle: bundle) : resource.label
            return (String(localized: "\(server): \(label) is high", bundle: bundle),
                    String(localized: "\(percent)% (threshold \(thresholdPercent)%)", bundle: bundle))
        case .networkNewDevice(let name, let address):
            return (String(localized: "New device on the network: \(name)", bundle: bundle), address)
        case .networkDeviceOffline(let name, let address):
            return (String(localized: "\(name) left the network", bundle: bundle), address)
        case .networkDeviceBackOnline(let name, let address):
            return (String(localized: "\(name) is back on the network", bundle: bundle), address)
        case .networkIPConflict(let address, let devices):
            return (String(localized: "IP conflict on \(address)", bundle: bundle), devices)
        case .networkSourceFailing(let source, let error):
            return (String(localized: "Can't read \(source)", bundle: bundle), error)
        case .networkSourceRecovered(let source):
            return (String(localized: "\(source) can be read again", bundle: bundle),
                    String(localized: "Network data from it is up to date", bundle: bundle))
        case .publicIPChanged(let old, let new, let holder):
            return (String(localized: "Public IP changed to \(new)", bundle: bundle),
                    [String(localized: "Was \(old)", bundle: bundle), holder].compactMap { $0 }.joined(separator: " · "))
        case .firewallDisabled(let server):
            return (String(localized: "\(server): the firewall was turned off", bundle: bundle),
                    String(localized: "ufw is no longer enabled on this server", bundle: bundle))
        case .firewallRulesChanged(let server):
            return (String(localized: "\(server): firewall rules changed", bundle: bundle),
                    String(localized: "They were changed outside SignalBar", bundle: bundle))
        case .firewallRulesUseOldIP(let old, let rules, let servers):
            return (String(localized: "Firewall rules still allow \(old)", bundle: bundle),
                    String(localized: "\(rules) rule(s) on \(servers) allow this Mac's previous address", bundle: bundle))
        }
    }
}
