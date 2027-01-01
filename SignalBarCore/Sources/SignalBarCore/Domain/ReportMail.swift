import Foundation

/// What an email says, in the order it says it. The relay draws it: this app
/// sends words and figures, never HTML, so that a token cannot be used to send
/// a mail of any look from the relay's domain.
public struct ReportMail: Encodable, Equatable, Sendable {
    public enum Tone: String, Encodable, Sendable { case good, warning, bad, muted }

    public struct Message: Encodable, Equatable, Sendable {
        public var title: String
        public var text: String

        public init(title: String, text: String) {
            self.title = title
            self.text = text
        }
    }

    public struct Status: Encodable, Equatable, Sendable {
        public var text: String
        public var tone: Tone

        public init(text: String, tone: Tone) {
            self.text = text
            self.tone = tone
        }
    }

    /// A cell for each day, red from the bottom by its share.
    public struct Days: Encodable, Equatable, Sendable {
        public var shares: [Double?]
        public var from: String
        public var to: String
        public var caption: String

        public init(shares: [Double?], from: String, to: String, caption: String) {
            self.shares = shares
            self.from = from
            self.to = to
            self.caption = caption
        }
    }

    public struct Figure: Encodable, Equatable, Sendable {
        public var label: String
        public var value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    public struct Summary: Encodable, Equatable, Sendable {
        public var status: Status?
        public var value: String
        public var caption: String
        public var days: Days?
        public var figures: [Figure]

        public init(status: Status?, value: String, caption: String, days: Days?, figures: [Figure]) {
            self.status = status
            self.value = value
            self.caption = caption
            self.days = days
            self.figures = figures
        }
    }

    public struct Row: Encodable, Equatable, Sendable {
        public var title: String
        public var detail: String?
        public var value: String?
        public var valueDetail: String?
        /// Of `value`.
        public var tone: Tone?
        /// A bar, 0 to 1.
        public var share: Double?

        public init(title: String, detail: String? = nil, value: String? = nil, valueDetail: String? = nil, tone: Tone? = nil, share: Double? = nil) {
            self.title = title
            self.detail = detail
            self.value = value
            self.valueDetail = valueDetail
            self.tone = tone
            self.share = share
        }
    }

    public struct Section: Encodable, Equatable, Sendable {
        public var title: String
        public var text: String?
        public var rows: [Row]
        /// One line each, under `rows`.
        public var listTitle: String?
        public var list: [Row]
        /// After the list.
        public var closing: Row?
        public var note: String?

        public init(title: String, text: String? = nil, rows: [Row] = [], listTitle: String? = nil, list: [Row] = [], closing: Row? = nil, note: String? = nil) {
            self.title = title
            self.text = text
            self.rows = rows
            self.listTitle = listTitle
            self.list = list
            self.closing = closing
            self.note = note
        }
    }

    /// "en" or "vi".
    public var language: String
    public var title: String
    public var subtitle: String?
    public var message: Message?
    public var summary: Summary?
    public var sections: [Section]
    public var notes: [String]
    public var footer: [String]

    public init(
        language: String, title: String, subtitle: String? = nil, message: Message? = nil, summary: Summary? = nil,
        sections: [Section] = [], notes: [String] = [], footer: [String] = []
    ) {
        self.language = language
        self.title = title
        self.subtitle = subtitle
        self.message = message
        self.summary = summary
        self.sections = sections
        self.notes = notes
        self.footer = footer
    }
}

/// Puts the emails into words. The host injects it, as it does for alerts: the
/// language picked in the app is not known here.
public protocol ReportMailWriting: Sendable {
    /// "en" or "vi".
    var language: String { get }
    func report(_ snapshot: ReportSnapshot) -> ReportMail
    func test() -> ReportMail
}
