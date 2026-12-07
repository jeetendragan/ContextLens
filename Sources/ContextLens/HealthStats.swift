import Foundation

/// Turns raw metric events into the numbers the Health pane shows. Pure: no UI, no I/O.
struct HealthStats {
    enum Range: String, CaseIterable, Identifiable {
        case day = "24 hours", week = "7 days", month = "30 days", quarter = "90 days"
        var id: String { rawValue }
        var seconds: TimeInterval {
            switch self {
            case .day: 86_400
            case .week: 7 * 86_400
            case .month: 30 * 86_400
            case .quarter: 90 * 86_400
            }
        }
        /// Chart buckets: hours for a day, days otherwise.
        var bucket: Calendar.Component { self == .day ? .hour : .day }
    }

    struct Point: Identifiable {
        let date: Date
        let series: String
        let value: Double
        var id: String { "\(series)-\(date.timeIntervalSince1970)" }
    }

    struct Count: Identifiable {
        let label: String
        let value: Int
        var id: String { label }
    }

    struct ErrorRow: Identifiable {
        let id = UUID()
        let date: Date
        let what: String
        let kind: String
        let detail: String
    }

    /// Headline numbers for one period.
    struct Summary {
        var lookups = 0                  // cards started (all sources, not follow-ups)
        var runs = 0                     // answers that ran to an end (not abandoned)
        var ok = 0, errors = 0, other = 0, cancelled = 0
        var successRate: Double?         // ok / runs
        var errorRate: Double?
        var topError: String?
        var firstTextP50: Double?        // ms
        var totalP50: Double?, totalP90: Double?
        var searchesPerCard: Double?
        var cost = 0.0
        var costPerCard: Double?
        var tokensIn = 0, tokensOut = 0

        var captures = 0
        var captureOK: Double?           // captures that became a card or a page
        var captureP50: Double?

        var highlights = 0
        var highlightOK: Double?
        var firstUnderlineP50: Double?
        var placementRate: Double?       // placed / (placed + unplaced)
        var highlightCacheRate: Double?  // passes answered from the cache without a Claude call
        var underlineOpens = 0

        var closedAnswered = 0
        var followUpRate: Double?
        var pinRate: Double?
        var previewRate: Double?
        var abandonRate: Double?         // closed or replaced before the answer finished
        var dwellP50: Double?            // how long answered cards stayed open, ms

        var crashes = 0
        var launches = 0
    }

    let range: Range
    let now: Date
    let current: Summary
    let previous: Summary
    var latency: [Point] = []
    var outcomes: [Point] = []
    var costSeries: [Point] = []
    var underlineSpeed: [Point] = []
    var kinds: [Count] = []
    var apps: [Count] = []
    var recentErrors: [ErrorRow] = []
    let hasData: Bool

    init(events all: [MetricEvent], range: Range, now: Date = Date()) {
        self.range = range
        self.now = now
        let start = now.addingTimeInterval(-range.seconds)
        let prevStart = start.addingTimeInterval(-range.seconds)
        let events = all.filter { $0.date >= start && $0.date <= now }
        let before = all.filter { $0.date >= prevStart && $0.date < start }
        current = Self.summarize(events)
        previous = Self.summarize(before)
        hasData = !events.isEmpty

        let cal = Calendar.current
        func bucket(_ d: Date) -> Date { cal.dateInterval(of: range.bucket, for: d)?.start ?? d }
        let cards = events.filter { $0.type == "card" }

        // Card speed per bucket: median time to first text, 90th percentile total.
        let okCards = cards.filter { $0.string("outcome") == "ok" }
        for (b, group) in Dictionary(grouping: okCards, by: { bucket($0.date) }) {
            let first = group.compactMap { $0.double("firstTextMs") }.filter { $0 >= 0 }
            if let p = Self.percentile(first, 0.5) { latency.append(Point(date: b, series: "First text (median)", value: p / 1000)) }
            if let p = Self.percentile(group.compactMap { $0.double("totalMs") }, 0.9) {
                latency.append(Point(date: b, series: "Full card (90th pct)", value: p / 1000))
            }
        }
        latency.sort { $0.date < $1.date }

        for (b, group) in Dictionary(grouping: cards, by: { bucket($0.date) }) {
            let ok = group.filter { $0.string("outcome") == "ok" }.count
            let err = group.filter { $0.string("outcome") == "error" }.count
            let other = group.count - ok - err
            outcomes.append(Point(date: b, series: "Answered", value: Double(ok)))
            outcomes.append(Point(date: b, series: "Failed", value: Double(err)))
            outcomes.append(Point(date: b, series: "Empty or abandoned", value: Double(other)))
        }
        outcomes.sort { $0.date < $1.date }

        let costly = events.filter { $0.type == "card" || $0.type == "highlight" }
        for (b, group) in Dictionary(grouping: costly, by: { bucket($0.date) }) {
            costSeries.append(Point(date: b, series: "Cost", value: group.compactMap { $0.double("cost") }.reduce(0, +)))
        }
        costSeries.sort { $0.date < $1.date }

        let passes = events.filter { $0.type == "highlight" && $0.string("outcome") == "ok" }
        for (b, group) in Dictionary(grouping: passes, by: { bucket($0.date) }) {
            let first = group.compactMap { $0.double("firstTermMs") }.filter { $0 >= 0 }
            if let p = Self.percentile(first, 0.5) {
                underlineSpeed.append(Point(date: b, series: "First underline (median)", value: p / 1000))
            }
        }
        underlineSpeed.sort { $0.date < $1.date }

        kinds = Self.top(okCards.compactMap { $0.string("kind") }, 8)
        apps = Self.top(events.filter { ($0.type == "card" && $0.string("source") != "follow-up") || $0.type == "highlight" }
            .compactMap { $0.string("app") }.filter { !$0.isEmpty }, 8)

        recentErrors = events.filter {
            ($0.type == "card" || $0.type == "highlight") && $0.string("outcome") == "error" || $0.type == "crash"
        }
        .suffix(12).reversed().map { e in
            switch e.type {
            case "crash":
                return ErrorRow(date: e.date, what: "App", kind: "unclean exit", detail: "Quit unexpectedly (crash or force quit)")
            case "highlight":
                return ErrorRow(date: e.date, what: "Underline", kind: e.string("errorKind") ?? "other",
                                detail: e.string("app") ?? "")
            default:
                let status = e.int("status").map { "HTTP \($0) · " } ?? ""
                return ErrorRow(date: e.date, what: "Card", kind: e.string("errorKind") ?? "other",
                                detail: status + (e.string("app") ?? "") + " · " + (e.string("model") ?? ""))
            }
        }
    }

    static func summarize(_ events: [MetricEvent]) -> Summary {
        var s = Summary()
        let cards = events.filter { $0.type == "card" }
        s.lookups = cards.filter { $0.string("source") != "follow-up" }.count
        s.cancelled = cards.filter { $0.string("outcome") == "cancelled" }.count
        let ran = cards.filter { $0.string("outcome") != "cancelled" }
        s.runs = ran.count
        s.ok = ran.filter { $0.string("outcome") == "ok" }.count
        s.errors = ran.filter { $0.string("outcome") == "error" }.count
        s.other = s.runs - s.ok - s.errors
        s.successRate = ratio(s.ok, s.runs)
        s.errorRate = ratio(s.errors, s.runs)
        s.topError = top(ran.compactMap { $0.string("errorKind") }, 1).first?.label
        s.abandonRate = ratio(s.cancelled, cards.count)

        let okCards = ran.filter { $0.string("outcome") == "ok" }
        s.firstTextP50 = percentile(okCards.compactMap { $0.double("firstTextMs") }.filter { $0 >= 0 }, 0.5)
        let totals = okCards.compactMap { $0.double("totalMs") }
        s.totalP50 = percentile(totals, 0.5)
        s.totalP90 = percentile(totals, 0.9)
        if !okCards.isEmpty {
            s.searchesPerCard = Double(okCards.compactMap { $0.int("searches") }.reduce(0, +)) / Double(okCards.count)
        }

        let highlights = events.filter { $0.type == "highlight" }
        s.cost = (cards + highlights).compactMap { $0.double("cost") }.reduce(0, +)
        s.costPerCard = cards.isEmpty ? nil : cards.compactMap { $0.double("cost") }.reduce(0, +) / Double(cards.count)
        s.tokensIn = (cards + highlights).compactMap { $0.int("inTok") }.reduce(0, +)
        s.tokensOut = (cards + highlights).compactMap { $0.int("outTok") }.reduce(0, +)

        let captures = events.filter { $0.type == "capture" }
        s.captures = captures.count
        s.captureOK = ratio(captures.filter { ["card", "link"].contains($0.string("outcome") ?? "") }.count, captures.count)
        s.captureP50 = percentile(captures.compactMap { $0.double("ms") }, 0.5)

        s.highlights = highlights.count
        let okPasses = highlights.filter { $0.string("outcome") == "ok" }
        s.highlightOK = ratio(okPasses.count, highlights.count)
        s.firstUnderlineP50 = percentile(okPasses.compactMap { $0.double("firstTermMs") }.filter { $0 >= 0 }, 0.5)
        let placed = highlights.compactMap { $0.int("marks") }.reduce(0, +)
        let missed = highlights.compactMap { $0.int("unplaced") }.reduce(0, +)
        s.placementRate = ratio(placed, placed + missed)
        s.highlightCacheRate = ratio(okPasses.filter { ($0.int("ai") ?? 0) == 0 && ($0.int("cached") ?? 0) > 0 }.count,
                                     okPasses.count)
        s.underlineOpens = events.filter { $0.type == "term_open" }.count

        let closed = events.filter { $0.type == "card_closed" && $0.bool("answered") }
        s.closedAnswered = closed.count
        s.followUpRate = ratio(closed.filter { ($0.int("followUps") ?? 0) > 0 }.count, closed.count)
        s.pinRate = ratio(closed.filter { $0.bool("pinned") }.count, closed.count)
        s.previewRate = ratio(closed.filter { ($0.int("previews") ?? 0) > 0 }.count, closed.count)
        s.dwellP50 = percentile(closed.compactMap { $0.double("lifetimeMs") }, 0.5)

        s.crashes = events.filter { $0.type == "crash" }.count
        s.launches = events.filter { $0.type == "launch" }.count
        return s
    }

    static func ratio(_ a: Int, _ b: Int) -> Double? { b > 0 ? Double(a) / Double(b) : nil }

    /// Nearest-rank percentile.
    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count)).rounded(.up)) - 1
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }

    static func top(_ labels: [String], _ n: Int) -> [Count] {
        Dictionary(grouping: labels, by: { $0 }).map { Count(label: $0.key, value: $0.value.count) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.label < $1.label }
            .prefix(n).map { $0 }
    }
}
