#if os(macOS)
import SwiftUI
import Charts
import MonitorCore

struct UsageAnalysisView: View {
    private enum Period: CaseIterable {
        case today, yesterday, week, month, monthToDate, year, all

        var title: LocalizedStringKey {
            switch self {
            case .today: "Today"
            case .yesterday: "Yesterday"
            case .week: "Last 7 days"
            case .month: "Last 30 days"
            case .monthToDate: "This month"
            case .year: "This year"
            case .all: "All recorded usage"
            }
        }
    }

    @ObservedObject var model: Model
    @State private var analysis: UsageAnalysis?
    @State private var error = false
    @State private var period = Period.month
    @AppStorage("usageLocalDays") private var localDays = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Range", selection: $period) {
                    ForEach(Period.allCases, id: \.self) { Text($0.title).tag($0) }
                }.fixedSize()
                Spacer()
                Picker("Day boundary", selection: $localDays) {
                    Text("UTC").tag(false)
                    Text("Local").tag(true)
                }.pickerStyle(.segmented).frame(width: 135)
            }

            if let analysis {
                analytics(analysis)
            } else if error || model.usageError {
                Label("Codex usage could not be read.", systemImage: "exclamationmark.circle")
            } else {
                Text("Waiting for the first local import…").foregroundStyle(.secondary)
            }
        }
        .task(id: model.usageUpdated) {
            do {
                let result = try await Task.detached(priority: .utility) { try LocalStore.loadUsageAnalysis() }.value
                if !Task.isCancelled { analysis = result; error = false }
            } catch {
                if !Task.isCancelled { self.error = true }
            }
        }
    }

    @ViewBuilder private func analytics(_ analysis: UsageAnalysis) -> some View {
        let zone = localDays ? analysis.localTimeZoneID.flatMap(TimeZone.init(identifier:)) ?? .current : TimeZone(secondsFromGMT: 0)!
        let selected = localDays ? analysis.localDays : analysis.days
        let dates = UsageDates(timeZone: zone)
        let bounds = bounds(for: period, dates: dates, earliest: selected.keys.min())
        let rows = dates.rows(start: bounds.0, end: bounds.1, data: selected)
        let total = rows.reduce(into: Usage()) { $0.add($1.usage) }
        let cache = total.input > 0 ? Double(total.cached) / Double(total.input) : nil
        let turns = total.completed + total.failed + total.interrupted + total.unknown
        let previous = period == .all ? nil : prior(rows: rows.count, before: bounds.0, dates: dates, data: selected)

        LabeledContent("Token", value: total.total.formatted()).font(.title3.bold())
        LabeledContent("Daily average", value: rows.isEmpty ? "—" : (Double(total.total) / Double(rows.count)).formatted(.number.precision(.fractionLength(0))))
        if let previous, previous.total > 0 {
            LabeledContent("Change from the previous period", value: (Double(total.total) / Double(previous.total) - 1).formatted(.percent.precision(.fractionLength(1))))
        }
        LabeledContent("Input · cached subset", value: "\(total.input.formatted()) · \(total.cached.formatted())")
        LabeledContent("Output · reasoning subset", value: "\(total.output.formatted()) · \(total.reasoning.formatted())")
        LabeledContent("Cache hit rate", value: cache?.formatted(.percent.precision(.fractionLength(1))) ?? "—")
        LabeledContent("Recorded turns", value: turns.formatted())
        LabeledContent("Observed success rate", value: total.completionRate?.formatted(.percent.precision(.fractionLength(1))) ?? "—")
        LabeledContent("Average Token per recorded turn", value: turns > 0 ? (total.total / turns).formatted() : "—")

        if rows.count >= 2 {
            Text("Daily Token").font(.headline)
            Chart(rows) { row in
                BarMark(x: .value("Date", row.date, unit: .day, calendar: dates.calendar),
                        y: .value("Token", row.usage.total))
                    .foregroundStyle(.tint)
                    .accessibilityLabel(row.date.formatted(.dateTime.month().day()))
                    .accessibilityValue(row.usage.total.formatted())
            }
            .environment(\.calendar, dates.calendar)
            .environment(\.timeZone, zone)
            .frame(height: 155)
        }

        let yearStart = dates.calendar.dateInterval(of: .year, for: dates.today)?.start ?? dates.today
        heatmap(dates: dates, start: yearStart, data: selected)
        if localDays {
            Text("Local day boundary · \(zone.identifier)").font(.caption).foregroundStyle(.secondary)
            if analysis.hasLegacyUTCTotals {
                Text("Previously imported totals are available in UTC. Local days cover events imported after the migration.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Text("Source: local Codex rollout records. Eligible new threads use per-request records when available. Earlier totals keep their original accounting.")
            .font(.caption).foregroundStyle(.secondary)
        if let updated = model.usageUpdated {
            Text("Last refresh \(updated, format: .dateTime.month().day().hour().minute())")
                .font(.caption).foregroundStyle(.secondary)
        }
        if model.usage?.restored == true {
            Label("Usage was restored from the local backup.", systemImage: "arrow.uturn.backward")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let summary = model.usage {
            if summary.conflicts > 0 { Text("Skipped conflicting files: \(summary.conflicts)").font(.caption).foregroundStyle(.secondary) }
            if summary.skippedRecords > 0 { Text("Unattributed records: \(summary.skippedRecords)").font(.caption).foregroundStyle(.secondary) }
            if let count = summary.unattributedForks, count > 0 { Text("Excluded fork histories: \(count)").font(.caption).foregroundStyle(.secondary) }
            if let count = summary.openTurns, count > 0 { Text("Turns without a terminal event: \(count)").font(.caption).foregroundStyle(.secondary) }
            if let count = summary.unreadableRollouts, count > 0 { Text("Unreadable rollouts in the last scan: \(count)").font(.caption).foregroundStyle(.secondary) }
            if let issues = summary.nativeIssues { nativeWarnings(issues) }
        }
    }

    @ViewBuilder private func nativeWarnings(_ issues: NativeUsageIssues) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if issues.ambiguousTransitions > 0 {
                Text("Uncertain changes in usage source: \(issues.ambiguousTransitions)")
            }
            if issues.responseConflicts > 0 {
                Text("Conflicting per-request records: \(issues.responseConflicts)")
            }
            if issues.unpairedLegacySamples > 0 {
                Text("Cumulative counts without corresponding requests: \(issues.unpairedLegacySamples)")
            }
            if issues.malformedReceipts > 0 {
                Text("Unusable per-request records: \(issues.malformedReceipts)")
            }
            if issues.capacityLimited > 0 {
                Text("Records excluded by the previous receipt limit: \(issues.capacityLimited)")
            }
        }.font(.caption).foregroundStyle(.secondary)
    }

    private func bounds(for period: Period, dates: UsageDates, earliest: String?) -> (Date, Date) {
        let today = dates.today
        switch period {
        case .today: return (today, today)
        case .yesterday: return (dates.shift(today, by: -1), dates.shift(today, by: -1))
        case .week: return (dates.shift(today, by: -6), today)
        case .month: return (dates.shift(today, by: -29), today)
        case .monthToDate: return (dates.calendar.dateInterval(of: .month, for: today)?.start ?? today, today)
        case .year: return (dates.calendar.dateInterval(of: .year, for: today)?.start ?? today, today)
        case .all: return (earliest.flatMap(dates.formatter.date(from:)) ?? today, today)
        }
    }

    private func prior(rows: Int, before start: Date, dates: UsageDates, data: [String: Usage]) -> Usage? {
        let end = dates.shift(start, by: -1)
        let result = dates.rows(start: dates.shift(start, by: -rows), end: end, data: data)
        guard result.contains(where: { data[$0.id] != nil }) else { return nil }
        return result.reduce(into: Usage()) { $0.add($1.usage) }
    }

    private func heatmap(dates: UsageDates, start: Date, data: [String: Usage]) -> some View {
        let firstColumn = dates.calendar.dateInterval(of: .weekOfYear, for: start)?.start ?? start
        let rows = dates.rows(start: firstColumn, end: dates.today, data: data)
        let peak = max(1, rows.filter { $0.date >= start }.map(\.usage.total).max() ?? 0)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Activity this year").font(.headline)
            ScrollView(.horizontal) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(9), spacing: 3), count: 7), spacing: 3) {
                    ForEach(rows) { row in
                        let hasData = row.usage.total > 0
                        let opacity = hasData ? 0.25 + 0.75 * sqrt(Double(row.usage.total) / Double(peak)) : 0.12
                        RoundedRectangle(cornerRadius: 2)
                            .fill(row.date < start ? Color.clear : (hasData ? Color.accentColor : Color.secondary).opacity(opacity))
                            .frame(width: 9, height: 9)
                            .help("\(row.id) · \(row.usage.total.formatted()) Token")
                            .accessibilityLabel("\(row.id) · \(row.usage.total.formatted()) Token")
                            .accessibilityHidden(row.date < start)
                    }
                }.padding(.bottom, 5)
            }
        }
    }
}

private struct UsageDates {
    struct Day: Identifiable {
        let id: String
        let date: Date
        let usage: Usage
    }

    let calendar: Calendar
    let formatter: DateFormatter
    var today: Date { calendar.startOfDay(for: Date()) }

    init(timeZone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        self.formatter = formatter
    }

    func shift(_ date: Date, by days: Int) -> Date {
        calendar.date(byAdding: .day, value: days, to: date) ?? date
    }

    func rows(start: Date, end: Date, data: [String: Usage]) -> [Day] {
        guard start <= end else { return [] }
        let count = calendar.dateComponents([.day], from: start, to: end).day ?? 0
        return (0...count).map { distance in
            let date = shift(start, by: distance)
            let key = formatter.string(from: date)
            return Day(id: key, date: date, usage: data[key] ?? Usage())
        }
    }
}
#endif
