import AppKit
import Foundation
import SignalBarCore
import UniformTypeIdentifiers

/// The save/open panel plumbing behind every "Export…"/"Import…" menu item.
///
/// The Domains list and the Servers list each had their own copy: configure
/// a panel for JSON, bail on cancel, do the work, and phrase the failure as
/// "Export failed: …". Only the middle step differs between them, so that's
/// the only part left to the caller.
///
/// Both functions return the message to show on failure, or `nil` when the
/// work succeeded *or* the user cancelled — a cancelled panel is a decision,
/// not an error, and shouldn't raise an alert.
@MainActor
enum JSONDocumentPanel {
    /// Asks where to save, then writes whatever `makeData` produces.
    static func export(suggestedName: String, makeData: () throws -> Data) -> String? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = suggestedName
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try makeData().write(to: url)
            return nil
        } catch {
            return "Export failed: \(error.localizedDescription)"
        }
    }

    /// Asks for a file, then hands its bytes to `apply`, which is where the
    /// caller decodes, stores, and reports whatever it imported.
    static func `import`(apply: (Data) throws -> Void) -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try apply(try Data(contentsOf: url))
            return nil
        } catch {
            return "Import failed: \(error.localizedDescription)"
        }
    }
}

/// The save panel for a domain's history, with a choice of what goes in.
@MainActor
final class HistoryExportPanel: NSObject {
    private let panel = NSSavePanel()
    private let kinds: [HistoryExport]
    private let fileName: (HistoryExport) -> String
    private let popup = NSPopUpButton()

    init(range: HistoryRange, fileName: @escaping (HistoryExport) -> String) {
        kinds = HistoryExport.available(for: range)
        self.fileName = fileName
        super.init()

        popup.addItems(withTitles: kinds.map { AppLocale.string($0.title) })
        popup.target = self
        popup.action = #selector(formatChanged)
        let label = NSTextField(labelWithString: AppLocale.string("Format") + ":")
        let row = NSStackView(views: [label, popup])
        row.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        popup.setAccessibilityLabel(AppLocale.string("Format"))
        panel.accessoryView = row
        panel.canCreateDirectories = true
        formatChanged()
    }

    private var kind: HistoryExport { kinds[max(popup.indexOfSelectedItem, 0)] }

    /// The name and its ending follow the format.
    @objc private func formatChanged() {
        panel.allowedContentTypes = [kind.isJSON ? .json : .commaSeparatedText]
        panel.nameFieldStringValue = fileName(kind)
    }

    /// `nil` when it was cancelled. Not `runModal()`: called from a block on
    /// the main queue, that would hold up everything else on it.
    func run() async -> (kind: HistoryExport, url: URL)? {
        guard await panel.begin() == .OK, let url = panel.url else { return nil }
        return (kind, url)
    }
}

extension HistoryExport {
    var title: LocalizedStringResource {
        switch self {
        case .days: "Daily Summary (CSV)"
        case .incidents: "Incidents (CSV)"
        case .checks: "Checks (CSV)"
        case .everything: "Everything (JSON)"
        }
    }

    /// Like "Example Shop incidents 2026-12-23 to 2026-12-29.csv".
    func fileName(for name: String, range: HistoryRange, now: Date = Date(), calendar: Calendar = .current) -> String {
        let what = switch self {
        case .days: "days"
        case .incidents: "incidents"
        case .checks: "checks"
        case .everything: "history"
        }
        let start = calendar.date(byAdding: .day, value: range == .day ? -1 : 1 - range.rawValue, to: now) ?? now
        let style = Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()
        // Neither is allowed in a file name.
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return "\(safe) \(what) \(start.formatted(style)) to \(now.formatted(style)).\(isJSON ? "json" : "csv")"
    }
}
