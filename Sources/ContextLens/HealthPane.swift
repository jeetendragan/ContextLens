import AppKit
import Charts
import Combine
import SwiftUI

/// The Health section of the main window: how well Context Lens is working, over time.
/// Everything is read from the local metrics files (see Metrics.swift).
struct HealthPane: View {
    @AppStorage("healthRange") private var rangeRaw = HealthStats.Range.week.rawValue
    @AppStorage("metricsEnabled") private var recording = true
    @State private var stats: HealthStats?
    @State private var confirmClear = false
    /// Debug harness: render these numbers instead of reading the files.
    private var fixed = false

    init(stats: HealthStats? = nil) {
        _stats = State(initialValue: stats)
        fixed = stats != nil
    }

    private var range: HealthStats.Range { fixed ? (stats?.range ?? .week) : HealthStats.Range(rawValue: rangeRaw) ?? .week }

    var body: some View {
        if fixed {
            page
        } else {
            ScrollView { page }
                .onAppear(perform: reload)
                .onChange(of: rangeRaw) { _, _ in reload() }
                .onReceive(NotificationCenter.default.publisher(for: .metricsChanged)
                    .debounce(for: .seconds(1), scheduler: RunLoop.main)) { _ in reload() }
                .confirmationDialog("Delete all recorded health data?", isPresented: $confirmClear) {
                    Button("Delete", role: .destructive) { Metrics.shared.clear() }
                } message: {
                    Text("This removes the metrics files on this Mac. It can't be undone.")
                }
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if let s = stats {
                if s.hasData { content(s) } else { empty }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .padding(20)
    }

    private func reload() {
        let r = range
        Task.detached(priority: .userInitiated) {
            let events = Metrics.shared.load(since: Date().addingTimeInterval(-2 * r.seconds))
            let s = HealthStats(events: events, range: r)
            await MainActor.run { stats = s }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Health").font(.title2.weight(.semibold))
                Text("Measured on this Mac only. Compared with the \(range.rawValue) before.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: $rangeRaw) {
                ForEach(HealthStats.Range.allCases) { Text($0.rawValue).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Menu {
                Toggle("Record health data", isOn: $recording)
                Button("Show data in Finder") { NSWorkspace.shared.open(Metrics.shared.directory) }
                Divider()
                Button("Delete all health data…") { confirmClear = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.path.ecg").font(.largeTitle).foregroundStyle(.secondary)
            Text("No lookups in the last \(range.rawValue) yet").font(.headline)
            Text(recording
                 ? "Use Context Lens as usual. Each card and underline pass is measured here."
                 : "Recording is off. Turn it on from the … menu above.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ s: HealthStats) -> some View {
        let c = s.current, p = s.previous

        section("Cards", "\(c.lookups) lookups · \(c.ok) answered")
        tiles {
            Tile(title: "Answered", value: pct(c.successRate), note: delta(c.successRate, p.successRate, higherIsBetter: true, percent: true))
            Tile(title: "First text (median)", value: secs(c.firstTextP50), note: delta(c.firstTextP50, p.firstTextP50, higherIsBetter: false))
            Tile(title: "Full card (p90)", value: secs(c.totalP90), note: delta(c.totalP90, p.totalP90, higherIsBetter: false))
            Tile(title: "Failed", value: pct(c.errorRate),
                 note: Note(text: c.topError.map { "Mostly \(Self.errorLabel($0))" } ?? "\(c.errors) errors", tone: c.errors > 0 ? .bad : .neutral))
        }
        if !s.latency.isEmpty {
            chartBox("Card speed", unit: "seconds") {
                Chart(s.latency) { pt in
                    LineMark(x: .value("Time", pt.date, unit: s.range.bucket), y: .value("Seconds", pt.value))
                        .foregroundStyle(by: .value("Series", pt.series))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                    PointMark(x: .value("Time", pt.date, unit: s.range.bucket), y: .value("Seconds", pt.value))
                        .foregroundStyle(by: .value("Series", pt.series))
                        .symbolSize(24)
                }
                .chartForegroundStyleScale(["First text (median)": Color.blue, "Full card (90th pct)": Color.purple])
                .chartXScale(domain: timeDomain(s))
                .chartLegend(position: .top, alignment: .leading)
            }
        }
        if !s.outcomes.isEmpty {
            chartBox("What happened to each card", unit: "cards") {
                Chart(s.outcomes) { pt in
                    BarMark(x: .value("Time", pt.date, unit: s.range.bucket), y: .value("Cards", pt.value))
                        .foregroundStyle(by: .value("Outcome", pt.series))
                        .cornerRadius(2)
                }
                .chartForegroundStyleScale(["Answered": Color.blue, "Failed": Color.red, "Empty or abandoned": Color.gray])
                .chartXScale(domain: timeDomain(s))
                .chartLegend(position: .top, alignment: .leading)
            }
        }

        section("Underlines", "\(c.highlights) passes · \(c.underlineOpens) terms opened")
        tiles {
            Tile(title: "With underlines", value: pct(c.highlightOK), note: delta(c.highlightOK, p.highlightOK, higherIsBetter: true, percent: true))
            Tile(title: "First underline", value: secs(c.firstUnderlineP50), note: delta(c.firstUnderlineP50, p.firstUnderlineP50, higherIsBetter: false))
            Tile(title: "Placed on screen", value: pct(c.placementRate), note: delta(c.placementRate, p.placementRate, higherIsBetter: true, percent: true))
            Tile(title: "From cache", value: pct(c.highlightCacheRate), note: Note(text: "No AI call needed", tone: .neutral))
        }
        if !s.underlineSpeed.isEmpty {
            chartBox("Time to first underline", unit: "seconds") {
                Chart(s.underlineSpeed) { pt in
                    LineMark(x: .value("Time", pt.date, unit: s.range.bucket), y: .value("Seconds", pt.value))
                        .foregroundStyle(Color.teal)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                    PointMark(x: .value("Time", pt.date, unit: s.range.bucket), y: .value("Seconds", pt.value))
                        .foregroundStyle(Color.teal)
                        .symbolSize(24)
                }
                .chartXScale(domain: timeDomain(s))
            }
        }

        section("Reading the screen and staying up", "\(c.captures) shortcut taps · \(c.launches) launches")
        tiles {
            Tile(title: "Taps that found text", value: pct(c.captureOK), note: delta(c.captureOK, p.captureOK, higherIsBetter: true, percent: true))
            Tile(title: "Reading time, median", value: ms(c.captureP50), note: delta(c.captureP50, p.captureP50, higherIsBetter: false))
            Tile(title: "Unexpected quits", value: "\(c.crashes)",
                 note: Note(text: c.crashes == 0 ? "None" : "Crash or force quit", tone: c.crashes == 0 ? .good : .bad))
            Tile(title: "Searches per card", value: c.searchesPerCard.map { String(format: "%.1f", $0) } ?? "–",
                 note: delta(c.searchesPerCard, p.searchesPerCard, higherIsBetter: false))
        }

        section("Engagement", "\(c.closedAnswered) answered cards closed")
        tiles {
            Tile(title: "Asked a follow-up", value: pct(c.followUpRate), note: delta(c.followUpRate, p.followUpRate, higherIsBetter: true, percent: true))
            Tile(title: "Opened a source", value: pct(c.previewRate), note: delta(c.previewRate, p.previewRate, higherIsBetter: true, percent: true))
            Tile(title: "Dragged to keep", value: pct(c.pinRate), note: delta(c.pinRate, p.pinRate, higherIsBetter: true, percent: true))
            Tile(title: "Closed before done", value: pct(c.abandonRate), note: delta(c.abandonRate, p.abandonRate, higherIsBetter: false, percent: true))
        }
        if let d = c.dwellP50 {
            Text("A typical answered card stays open for \(secs(d)).").font(.caption).foregroundStyle(.secondary)
        }

        section("Cost", "\(Self.tokens(c.tokensIn)) in · \(Self.tokens(c.tokensOut)) out, at API list prices")
        tiles {
            Tile(title: "Spent", value: money(c.cost), note: delta(c.cost, p.cost, higherIsBetter: false))
            Tile(title: "Per card", value: c.costPerCard.map(money) ?? "–", note: delta(c.costPerCard, p.costPerCard, higherIsBetter: false))
        }
        if s.costSeries.contains(where: { $0.value > 0 }) {
            chartBox("Spend", unit: "US dollars") {
                Chart(s.costSeries) { pt in
                    BarMark(x: .value("Time", pt.date, unit: s.range.bucket), y: .value("USD", pt.value))
                        .foregroundStyle(Color.blue)
                        .cornerRadius(2)
                }
                .chartXScale(domain: timeDomain(s))
            }
        }

        if !s.kinds.isEmpty || !s.apps.isEmpty {
            section("What you look up", nil)
            HStack(alignment: .top, spacing: 14) {
                if !s.kinds.isEmpty { countChart("Kinds of things", s.kinds) }
                if !s.apps.isEmpty { countChart("Apps", s.apps) }
            }
        }

        if !s.recentErrors.isEmpty {
            section("Recent problems", nil)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(s.recentErrors) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
                        Text(e.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .frame(width: 110, alignment: .leading)
                        Text("\(e.what): \(Self.errorLabel(e.kind))").font(.callout)
                        Text(e.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                    }
                    .padding(.vertical, 5)
                    Divider()
                }
            }
        }
    }

    // MARK: Pieces

    /// The whole selected period, so a quiet stretch shows as empty rather than stretching the data.
    private func timeDomain(_ s: HealthStats) -> ClosedRange<Date> {
        let cal = Calendar.current
        let start = cal.dateInterval(of: s.range.bucket, for: s.now.addingTimeInterval(-s.range.seconds))?.start
            ?? s.now.addingTimeInterval(-s.range.seconds)
        let end = cal.dateInterval(of: s.range.bucket, for: s.now)?.end ?? s.now
        return start...end
    }

    private func section(_ title: String, _ subtitle: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.top, 6)
    }

    private func tiles<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), spacing: 10)], alignment: .leading, spacing: 10) {
            content()
        }
    }

    private func chartBox<C: View>(_ title: String, unit: String, @ViewBuilder _ chart: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.subheadline.weight(.medium))
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
            chart().frame(height: 150)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func countChart(_ title: String, _ counts: [HealthStats.Count]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.medium))
            Chart(counts) { c in
                BarMark(x: .value("Count", c.value), y: .value(title, c.label))
                    .foregroundStyle(Color.blue)
                    .cornerRadius(2)
                    .annotation(position: .trailing) {
                        Text("\(c.value)").font(.caption2).foregroundStyle(.secondary)
                    }
            }
            .chartXAxis(.hidden)
            .frame(height: CGFloat(counts.count) * 22 + 10)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    // MARK: Formatting

    private func pct(_ v: Double?) -> String { v.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }
    private func secs(_ ms: Double?) -> String { ms.map { String(format: "%.1f s", $0 / 1000) } ?? "–" }
    private func ms(_ v: Double?) -> String { v.map { $0 < 1000 ? "\(Int($0)) ms" : String(format: "%.1f s", $0 / 1000) } ?? "–" }
    private func money(_ v: Double) -> String { v < 0.01 && v > 0 ? String(format: "$%.4f", v) : String(format: "$%.2f", v) }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM tokens", Double(n) / 1e6)
            : n >= 1000 ? String(format: "%.0fK tokens", Double(n) / 1e3) : "\(n) tokens"
    }

    static func errorLabel(_ kind: String) -> String {
        switch kind {
        case "rate_limit": "rate limited"
        case "overloaded": "API overloaded"
        case "auth": "API key problem"
        case "server": "API server error"
        case "bad_request": "request rejected"
        case "network": "network error"
        case "timeout": "timed out"
        case "stream": "stream broke"
        default: kind.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// "▲ 12% vs before", green when it moved the good way.
    private func delta(_ now: Double?, _ before: Double?, higherIsBetter: Bool, percent: Bool = false) -> Note {
        guard let now, let before else { return Note(text: before == nil ? "No earlier data" : "", tone: .neutral) }
        let diff: Double
        let text: String
        if percent {
            diff = (now - before) * 100
            guard abs(diff) >= 0.5 else { return Note(text: "Same as before", tone: .neutral) }
            text = String(format: "%@ %.0f pts vs before", diff > 0 ? "▲" : "▼", abs(diff))
        } else {
            guard before != 0 else { return Note(text: "", tone: .neutral) }
            diff = (now - before) / before * 100
            guard abs(diff) >= 1 else { return Note(text: "Same as before", tone: .neutral) }
            text = String(format: "%@ %.0f%% vs before", diff > 0 ? "▲" : "▼", abs(diff))
        }
        let better = (diff > 0) == higherIsBetter
        return Note(text: text, tone: better ? .good : .bad)
    }
}

struct Note {
    enum Tone { case good, bad, neutral }
    var text: String
    var tone: Tone
}

private struct Tile: View {
    let title: String
    let value: String
    let note: Note

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(value).font(.title2.weight(.semibold).monospacedDigit())
            Text(note.text.isEmpty ? " " : note.text)
                .font(.caption2)
                .foregroundStyle(note.tone == .good ? Color.green : note.tone == .bad ? Color.red : Color.secondary)
                .lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }
}
