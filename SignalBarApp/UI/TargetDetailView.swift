import Charts
import SignalBarCore
import SwiftUI

struct TargetDetailView: View {
    let targetId: Int64

    @State private var viewModel = TargetDetailViewModel(
        repo: AppDatabase.shared.map { TargetRepository(dbQueue: $0.dbQueue) },
        historyRepo: AppDatabase.shared.map { HistoryRepository(dbQueue: $0.dbQueue) }
    )
    @AppStorage(HistoryRange.storageKey) private var range = HistoryRange.day
    private let navigationState = AppNavigationState.shared
    @State private var isShowingCalendar = false
    @State private var isShowingBriefFailures = false
    @State private var isShowingAllIncidents = false

    /// Incidents listed before "Show All".
    private static let incidentLimit = 20

    var body: some View {
        Group {
            if let detail = viewModel.detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack {
                            rangePicker
                            Spacer()
                            exportMenu
                        }
                        statTiles(detail)
                        if detail.target.checkHTTP || detail.history.summary.watchedPercent ?? 0 > 0 {
                            strip(detail)
                            latencyChart(detail)
                            incidentsList(detail)
                        } else {
                            Text("HTTP checks are off for this domain.").foregroundStyle(Theme.muted)
                        }
                        historyTable(detail)
                    }
                    .padding()
                }
                .pageTitle(verbatim: detail.target.name)
            } else if let error = viewModel.readError {
                ContentUnavailableView {
                    Label("Couldn't Read the History", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Try Again") { viewModel.retry() }
                }
            } else if viewModel.targetId != nil {
                // Read before the first frame, so nothing here is on its way.
                ContentUnavailableView("Domain not found", systemImage: "questionmark.circle", description: Text("It was deleted."))
            } else {
                // Something to appear, or `onAppear` below never runs.
                Color.clear
            }
        }
        .onAppear {
            viewModel.range = range
            viewModel.start(targetId: targetId)
            navigationState.openDomain = viewModel
        }
        .onDisappear {
            viewModel.stop()
            if !viewModel.isOpen, navigationState.openDomain === viewModel { navigationState.openDomain = nil }
            navigationState.refreshMenus()
        }
        .onChange(of: viewModel.canExport, initial: true) { navigationState.refreshMenus() }
        .alert("Couldn't Export the History", isPresented: Binding(
            get: { viewModel.exportError != nil },
            set: { if !$0 { viewModel.exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: viewModel.exportError ?? "")
        }
        .onChange(of: range) { _, new in
            viewModel.range = new
            isShowingBriefFailures = false
            isShowingAllIncidents = false
        }
    }

    private var rangePicker: some View {
        Picker("Period", selection: $range) {
            ForEach(viewModel.ranges, id: \.self) { range in
                Text(range.shortTitle).tag(range).accessibilityLabel(Text(range.title))
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .tint(Theme.accentFill)
        .fixedSize()
    }

    private var exportMenu: some View {
        Menu {
            Button("Copy Summary") { viewModel.copySummary() }
            Button("Export History…") { viewModel.export() }
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .menuStyle(.button)
        .glassButton()
        .fixedSize()
        .disabled(!viewModel.canExport)
    }

    // MARK: - Figures

    private func statTiles(_ detail: TargetDetail) -> some View {
        let summary = detail.history.summary
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 3)
        return LazyVGrid(columns: columns, spacing: 12) {
            tile(
                // The same word in both languages: "Uptime" of a server is a time.
                Text(verbatim: "Uptime"), systemImage: "gauge.with.needle",
                value: summary.uptimePercent.map(UptimeText.percent) ?? "—",
                note: summary.watchedPercent.flatMap { $0 < 95 ? Text("Watched \($0)%") : nil }
            )
            tile(
                Text("Downtime"), systemImage: "arrow.down",
                value: summary.uptimePercent == nil ? "—" : UptimeText.duration(summary.downSecs)
            )
            tile(
                Text("Incidents"), systemImage: "exclamationmark.triangle",
                value: "\(viewModel.incidents.count)",
                note: viewModel.briefFailures.isEmpty ? nil : Text("+\(viewModel.briefFailures.count) brief")
            )
            tile(
                Text("Response"), systemImage: "bolt",
                value: summary.averageMs.map { "\($0) ms" } ?? "—",
                note: viewModel.percentiles.map { Text(verbatim: "p95 \($0.p95) ms") }
            )
            expiryTile("SSL Expires", systemImage: "lock", date: detail.sslStatus?.expiryDate)
            expiryTile("Domain Expires", systemImage: "globe", date: detail.domainStatus?.expiryDate)
        }
    }

    private func expiryTile(_ title: LocalizedStringKey, systemImage: String, date: Date?) -> some View {
        let days = date.map { Int(($0.timeIntervalSinceNow / 86_400).rounded(.down)) }
        return tile(
            Text(title), systemImage: systemImage,
            value: date.map { AppLocale.date($0, .abbreviated, time: .omitted) } ?? "—",
            note: days.map { $0 < 0 ? Text("Expired") : Text("in \($0) days") }
        )
    }

    /// The second line keeps its height when empty, so the figures of a row
    /// stand on one line.
    private func tile(_ title: Text, systemImage: String, value: String, note: Text? = nil) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    title.font(.subheadline.weight(.medium))
                } icon: {
                    Image(systemName: systemImage)
                }
                .foregroundStyle(.secondary)
                Text(verbatim: value)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                (note ?? Text(verbatim: " ")).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Each day

    private func strip(_ detail: TargetDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(range == .day ? "Each 20 minutes" : "Each day").font(.headline)
            if range != .day, let building = detail.building {
                VStack(alignment: .leading, spacing: 8) {
                    building.title.font(.system(size: 13, weight: .semibold).monospacedDigit())
                    ProgressView(value: Double(building.done), total: Double(building.total)).tint(Theme.accentFill).labelsHidden()
                    Text("The rest of the page works meanwhile.").font(.caption).foregroundStyle(Theme.muted)
                }
                .padding(14)
                .cardSurface()
                .accessibilityElement(children: .combine)
            } else {
                days(detail)
            }
        }
    }

    private func days(_ detail: TargetDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                if range == .day {
                    CheckBars(timeline: detail.timeline ?? DayTimeline(endingAt: Date()))
                } else {
                    DayStrip(cells: viewModel.cells, summary: range.spoken(detail.history.summary, incidents: viewModel.incidents.count)) { viewModel.selectedDay = $0 }
                }
            }
            .frame(height: 44)
            // Room for the text above the bar under the pointer.
            .padding(.top, 14)
            HStack {
                range == .day ? Text("24 hours ago") : Text("\(range.rawValue - 1) days ago")
                Spacer()
                range == .day ? Text("Now") : Text("Today")
            }
            .font(.caption)
            .foregroundStyle(Theme.muted)
            stripNote(detail).font(.caption).foregroundStyle(Theme.muted)
        }
        .padding(14)
        .cardSurface()
    }

    private func stripNote(_ detail: TargetDetail) -> Text {
        let summary = detail.history.summary
        guard summary.uptimePercent != nil, let watched = summary.watchedPercent else { return Text("No checks in this period.") }
        var note = Text(range.watched(watched))
        if let first = viewModel.firstDay, let start = viewModel.cells.first?.start, first > start {
            note = Text("Watching since \(AppLocale.date(first, .abbreviated, time: .omitted))")
        }
        guard summary.unreachable > 0 else { return note }
        return Text("\(note) · \(Text("\(summary.unreachable) checks made while this Mac was offline are not counted"))")
    }

    // MARK: - Latency

    private func latencyChart(_ detail: TargetDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Latency").font(.headline)
                (range == .day ? Text("every check") : Text("average a day, up to p95"))
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                Spacer()
                if let percentiles = viewModel.percentiles {
                    Text(verbatim: "p50 \(percentiles.p50) ms · p95 \(percentiles.p95) ms")
                        .font(.subheadline.monospacedDigit())
                } else if viewModel.isReadingPercentiles {
                    SkeletonBlock(width: 130, height: 11).skeleton()
                }
            }
            Chart {
                ForEach(viewModel.latency) { point in
                    if let p95 = point.p95 {
                        AreaMark(
                            x: .value("Time", point.date), yStart: .value("ms", point.ms), yEnd: .value("ms", max(p95, point.ms)),
                            series: .value("Run", point.run)
                        )
                        .foregroundStyle(Theme.accent.opacity(0.2))
                    }
                    LineMark(x: .value("Time", point.date), y: .value("ms", point.ms), series: .value("Run", point.run))
                        .foregroundStyle(Theme.accent)
                        .lineStyle(StrokeStyle(lineWidth: range == .day ? 1.5 : 2))
                }
                if range == .day {
                    ForEach(detail.lastDay.filter { !$0.success && !$0.isMacOffline }) { check in
                        PointMark(x: .value("Time", check.checkedAt), y: .value("ms", 0))
                            .foregroundStyle(Theme.bad)
                    }
                }
            }
            // Room for half a label at both ends.
            .chartXScale(domain: chartSpan, range: .plotDimension(padding: 26))
            .chartXAxis {
                AxisMarks(preset: .aligned, values: .automatic(desiredCount: 6)) { value in
                    AxisGridLine().foregroundStyle(Theme.line)
                    AxisValueLabel { if let date = value.as(Date.self) { Text(verbatim: axisLabel(date)) } }
                }
            }
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine().foregroundStyle(Theme.line)
                    AxisValueLabel { if let ms = value.as(Double.self) { Text(verbatim: "\(Int(ms)) ms") } }
                }
            }
            .frame(height: 160)
            .overlay {
                if viewModel.latency.isEmpty {
                    Text("No checks in this period.").foregroundStyle(Theme.muted)
                }
            }
            .padding(14)
            .cardSurface()
        }
    }

    private func axisLabel(_ date: Date) -> String {
        let style = Date.FormatStyle(locale: AppLocale.formatLocale)
        return date.formatted(range == .day ? style.hour().minute() : range == .year ? style.month() : style.day().month())
    }

    /// The whole range, so a day without checks is a gap and not a jump.
    private var chartSpan: ClosedRange<Date> {
        let now = Date()
        guard range != .day, let first = viewModel.cells.first?.start, let last = viewModel.cells.last?.start, first < last else {
            return now.addingTimeInterval(-86_400)...now
        }
        return first...last
    }

    // MARK: - Incidents

    private func incidentsList(_ detail: TargetDetail) -> some View {
        let incidents = viewModel.incidents.sorted { ($0.endedAt == nil ? 1 : 0, $0.startedAt) > ($1.endedAt == nil ? 1 : 0, $1.startedAt) }
        let brief = viewModel.briefFailures
        let shown = isShowingAllIncidents ? incidents[...] : incidents.prefix(Self.incidentLimit)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Incidents").font(.headline)
                Text(range.title).font(.subheadline).foregroundStyle(Theme.muted)
            }
            if incidents.isEmpty, brief.isEmpty {
                Text("No incidents in this window.").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element.startedAt) { index, incident in
                        if index > 0 { Divider() }
                        incidentRow(incident)
                    }
                    if incidents.count > shown.count {
                        Divider()
                        Button("Show All \(incidents.count)") { isShowingAllIncidents = true }
                            .buttonStyle(.plain).foregroundStyle(Theme.accent).fontWeight(.medium)
                            .padding(.vertical, 9)
                    }
                    if !brief.isEmpty {
                        if !incidents.isEmpty { Divider() }
                        briefRow(brief)
                        if isShowingBriefFailures {
                            ForEach(brief, id: \.startedAt) { incident in
                                Divider()
                                incidentRow(incident)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .cardSurface()
            }
        }
    }

    private func briefRow(_ brief: [IncidentRecord]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary).frame(width: 16)
            (brief.allSatisfy { $0.failedChecks == 1 }
                ? Text("\(brief.count) brief failures, one check each") : Text("\(brief.count) brief failures"))
            Spacer()
            Button(isShowingBriefFailures ? "Hide" : "Show") { isShowingBriefFailures.toggle() }
                .buttonStyle(.plain).foregroundStyle(Theme.accent).fontWeight(.medium)
        }
        .padding(.vertical, 9)
    }

    private func incidentRow(_ incident: IncidentRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: incident.endedAt == nil ? "exclamationmark.circle.fill" : "checkmark")
                .foregroundStyle(incident.endedAt == nil ? Theme.bad : .secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                incidentTitle(incident)
                if let error = incident.errorMessage {
                    Text(verbatim: CheckFailure.describe(error)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private func incidentTitle(_ incident: IncidentRecord) -> Text {
        let start = Date(timeIntervalSince1970: Double(incident.startedAt))
        guard let endedAt = incident.endedAt else { return Text("\(UptimeText.moment(start)) — ongoing") }
        let end = Date(timeIntervalSince1970: Double(endedAt))
        let until = Calendar.current.isDate(start, inSameDayAs: end)
            ? end.formatted(Date.FormatStyle(locale: AppLocale.formatLocale).hour().minute()) : UptimeText.moment(end)
        let line = "\(UptimeText.moment(start)) → \(until) · \(UptimeText.duration(endedAt - incident.startedAt))"
        guard let unwatched = viewModel.unwatchedSecs(of: incident) else { return Text(verbatim: line) }
        return Text("\(line), \(UptimeText.duration(unwatched)) of it not watched")
    }

    // MARK: - History

    private func historyTable(_ detail: TargetDetail) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text("History").font(.headline)
                Spacer()
                // `DatePicker`'s own field style on macOS ignores
                // `.datePickerStyle(.compact)` (that style only exists on
                // iOS — macOS falls back to the same stepper-field look
                // either way) and its text-field editor leaves a component
                // stuck permanently highlighted blue once clicked. A plain
                // `Button` showing the formatted date, popping a real
                // `.graphical` calendar, sidesteps both: no text-editing
                // field means no stuck selection, and it reads as one
                // pill-shaped control like the Overview search field.
                Button {
                    isShowingCalendar = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "calendar")
                            .foregroundStyle(.secondary)
                        Text(AppLocale.date(viewModel.selectedDay, .abbreviated, time: .omitted))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.4), in: Capsule())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $isShowingCalendar) {
                    DatePicker("", selection: $viewModel.selectedDay, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                        .padding()
                        .onChange(of: viewModel.selectedDay) { _, _ in isShowingCalendar = false }
                }
            }
            if viewModel.isSelectedDayDeleted {
                Text("Checks older than \(detail.retentionDays) days are not kept. The daily summary is.").foregroundStyle(.secondary)
            } else if viewModel.dayHistory.isEmpty {
                Text("No checks on this day.").foregroundStyle(.secondary)
            } else {
                Table(viewModel.dayHistory) {
                    TableColumn("Time") { Text(AppLocale.date($0.checkedAt, .omitted, time: .standard)) }
                    TableColumn("Status") { check in
                        let status: TargetStatus = check.success ? .up : check.isMacOffline ? .macOffline : .down
                        Text(status.localizedLabel).foregroundStyle(status.color)
                    }
                    TableColumn("Code") { Text($0.statusCode.map(String.init) ?? "—") }
                    TableColumn("Response") { Text($0.responseTimeMs.map { "\($0) ms" } ?? "—") }
                    TableColumn("Error") { Text(verbatim: $0.errorMessage.map(CheckFailure.describe) ?? "—") }
                }
                .frame(minHeight: 200)
            }
        }
    }
}
