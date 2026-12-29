import AppKit
import SwiftUI

/// SignalBar's colours, taken from the icon's gradient, each with its own
/// light and dark step. Text and status colours keep at least 4.5:1 on
/// `card` and `window` in both.
enum Theme {
    static let accent = Color(light: 0x4347C9, dark: 0x93B4FD)
    /// Text and symbols on a surface filled with `accent`.
    static let onAccent = Color(light: 0xFFFFFF, dark: 0x0B1030)
    /// Behind accent text, and the selected row.
    static let accentSoft = Color(light: 0x93B4FD, dark: 0x93B4FD, lightAlpha: 0.20, darkAlpha: 0.14)
    /// What the system fills under a white label or check mark: main buttons,
    /// segmented controls, checkboxes, a selected table row. The window's own
    /// tint is `accent`, too light for that in the dark, so these set it.
    static let accentFill = Color(light: 0x4347C9, dark: 0x5563E0)

    static let window = Color(nsColor: windowNSColor)
    static let windowNSColor = NSColor.dynamic(light: 0xF8F9FB, dark: 0x121317)
    static let panel = Color(light: 0xEEEFF4, dark: 0x17191F)
    static let card = Color(light: 0xFFFFFF, dark: 0x1C1E24)
    /// Tiles and neutral tags on a card.
    static let well = Color(light: 0xECEEF3, dark: 0x272830)
    static let line = Color(light: 0xDEE0E8, dark: 0x2C2E35)

    /// Second and third level text. The system's own secondary colour is
    /// below 4.5:1 on a white card.
    static let text2 = Color(light: 0x3D404D, dark: 0xC8CAD0)
    static let muted = Color(light: 0x5A5E6C, dark: 0x9C9FAB)

    static let good = Color(light: 0x15803D, dark: 0x4ADE80)
    static let warning = Color(light: 0xA8500A, dark: 0xFDBA4D)
    static let bad = Color(light: 0xC52A2A, dark: 0xFF7B7B)
    static let badSoft = Color(light: 0xEF4444, dark: 0xFF7B7B, lightAlpha: 0.12, darkAlpha: 0.13)

    static let cardRadius: CGFloat = 16
}

extension NSColor {
    static func dynamic(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
}

extension Color {
    init(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) {
        self.init(nsColor: .dynamic(light: light, dark: dark, lightAlpha: lightAlpha, darkAlpha: darkAlpha))
    }
}

private struct MainButtonStyle: PrimitiveButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var activeState

    func makeBody(configuration: Configuration) -> some View {
        let button = Button(role: configuration.role, action: configuration.trigger) {
            // Behind another window macOS takes the accent away and greys the
            // label on top of that, down to 2:1. The grey surface alone says it.
            if isEnabled, activeState == .inactive {
                configuration.label.foregroundStyle(Color.primary)
            } else {
                configuration.label
            }
        }
        .tint(Theme.accentFill)
        if #available(macOS 26, *) {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }
}

/// A `GroupBox` as a card: its title above, its content on the card.
struct CardGroupBoxStyle: GroupBoxStyle {
    @Environment(\.redactionReasons) private var redaction

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            configuration.label.font(.headline)
            Group {
                // Inside the card, so the band crosses the blocks and not the
                // card itself.
                if redaction.contains(.placeholder) {
                    configuration.content.skeleton()
                } else {
                    configuration.content
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .cardSurface()
        }
    }
}

extension View {
    /// The surface every card shares.
    func cardSurface(_ fill: Color = Theme.card, radius: CGFloat = Theme.cardRadius) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.line))
    }

    /// Liquid Glass where the system has it, a standard button before that.
    @ViewBuilder
    func glassButton() -> some View {
        if #available(macOS 26, *) {
            // With an inherited tint a plain glass button fills with it.
            buttonStyle(.glass).tint(nil as Color?)
        } else {
            buttonStyle(.bordered)
        }
    }

    /// The one main button of a screen.
    func mainButton() -> some View { buttonStyle(MainButtonStyle()) }

    /// The page colour behind a list, form or table instead of the system's.
    func themedPage() -> some View {
        scrollContentBackground(.hidden).background(Theme.window)
    }
}

extension ToolbarContent {
    /// Text in a toolbar without the glass capsule that makes it look like a button.
    @ToolbarContentBuilder
    func withoutGlass() -> some ToolbarContent {
        if #available(macOS 26, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

// MARK: - Lists drawn as cards

extension View {
    /// A row that is part of the page, not of the list: it can't be selected.
    func pageRow(top: CGFloat = 0, bottom: CGFloat = 0) -> some View {
        // The space is part of the content: a list on the Mac drops the
        // vertical part of a row's insets.
        padding(.top, top)
            .padding(.bottom, bottom)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .selectionDisabled()
    }

    /// The space around the content of a row on a card.
    func cardPadding() -> some View {
        padding(.horizontal, 16).padding(.vertical, 11).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One row of a group's card: the first and last round its corners.
    func cardRow(isFirst: Bool, isLast: Bool, isSelected: Bool = false) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isFirst ? Theme.cardRadius : 0, bottomLeadingRadius: isLast ? Theme.cardRadius : 0,
            bottomTrailingRadius: isLast ? Theme.cardRadius : 0, topTrailingRadius: isFirst ? Theme.cardRadius : 0,
            style: .continuous
        )
        // Behind the content rather than as the list's row background, which
        // is wider than the page's other rows.
        return background {
            shape.fill(Theme.card)
                .overlay { if isSelected { shape.fill(Theme.accentSoft) } }
                .overlay { shape.strokeBorder(Theme.line) }
                .padding(.top, isFirst ? 0 : -1)
        }
        .background(PlainSelection())
        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }
}

/// The title above a card, with how many rows it has.
struct CardHeader: View {
    let title: Text
    var count: Int?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            title.font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary)
            if let count {
                Text(verbatim: "\(count)").font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
        }
        .padding(.leading, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Turns off a list's own selection drawing, for rows that draw theirs: it
/// fills the row with the accent and turns its text white, over whatever the
/// row shows.
struct PlainSelection: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? Probe)?.apply() }

    private final class Probe: NSView {
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }

        func apply() {
            var view = superview
            while let current = view, !(current is NSTableView) { view = current.superview }
            guard let table = view as? NSTableView, table.selectionHighlightStyle != .none else { return }
            table.selectionHighlightStyle = .none
        }
    }
}

extension View {
    /// A page's title in the language picked in Settings. `navigationTitle`
    /// hands its text to the window, which reads the system's language.
    func pageTitle(_ title: LocalizedStringResource) -> some View { modifier(PageTitle(title: title)) }

    /// The title of a page named after what it shows, such as a server.
    func pageTitle(verbatim title: String) -> some View { navigationTitle(title).solidTitleBar() }

    /// The title bar is transparent: without this, what scrolls under it
    /// shows through the title.
    fileprivate func solidTitleBar() -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: 0).background(Theme.window, ignoresSafeAreaEdges: .top)
        }
    }
}

private struct PageTitle: ViewModifier {
    let title: LocalizedStringResource
    /// Read so the title is made again when the language changes.
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        content.navigationTitle(Text(verbatim: AppLocale.string(title))).solidTitleBar()
    }
}
