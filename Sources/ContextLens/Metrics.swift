import Foundation

/// Local, private health metrics: one JSON object per line in
/// ~/Library/Application Support/Context Lens/metrics/events-YYYY-MM.jsonl.
/// Nothing leaves the Mac. The Health pane reads these files back.
///
/// Event types (field "type"):
/// - launch: app started (`version`, `model`, `hotkey` registered, `uncleanExit` if the last run didn't quit cleanly)
/// - crash: the previous run ended without quitting (crash, force quit, or kill), with its start time
/// - capture: a tap of the shortcut read the screen (`app`, `outcome` card|link|empty|no-ax|card-noword, `ms`, `how`)
/// - card: one answer finished (`outcome` ok|error|refusal|max_tokens|pause_turn|empty|cancelled, `errorKind`,
///   `status`, `model`, `source` tap|underline|stacked|page|follow-up, `kind` entity type from the card,
///   `firstSearchMs`, `firstTextMs`, `totalMs`, `searches`, tokens, `cost`, `sources`, `chars`)
/// - card_closed: a card went away (`lifetimeMs`, `followUps`, `pinned`, `previews`, `answered`)
/// - highlight: one hold-to-underline pass (`outcome`, `readMs`, `firstTermMs`, `totalMs`, `marks`, `unplaced`,
///   `cached`, `ai`, `ocrPlaced`, tokens, `cost`)
/// - term_open: an underlined term opened a card (`kind`, `via` hover|click)
/// - preview: a page preview opened (`from` card|pointer)
final class Metrics: @unchecked Sendable {
    static let shared = Metrics()
    static let schema = 1

    private let queue = DispatchQueue(label: "com.jeet.ContextLens.metrics")
    let directory: URL
    private var runningFile: URL { directory.appendingPathComponent("running.json") }

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("Context Lens/metrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    var enabled: Bool {
        UserDefaults.standard.object(forKey: "metricsEnabled") as? Bool ?? true
    }

    /// Appends one event. Safe from any thread; writes happen off the caller's thread.
    /// Set while the debug harness stages demos, so they don't count as real use.
    nonisolated(unsafe) static var paused = false

    func record(_ type: String, _ fields: [String: Any] = [:]) {
        guard enabled, !Self.paused else { return }
        var obj = fields
        obj["type"] = type
        obj["t"] = Date().timeIntervalSince1970
        obj["v"] = Self.schema
        guard JSONSerialization.isValidJSONObject(obj),
              var line = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        let file = currentFile()
        queue.async {
            if let h = try? FileHandle(forWritingTo: file) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: line)
            } else {
                try? line.write(to: file, options: .atomic)
            }
        }
        NotificationCenter.default.post(name: .metricsChanged, object: nil)
    }

    private func currentFile() -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        f.locale = Locale(identifier: "en_US_POSIX")
        return directory.appendingPathComponent("events-\(f.string(from: Date())).jsonl")
    }

    /// Every event since `since`, oldest first.
    func load(since: Date? = nil) -> [MetricEvent] {
        queue.sync {}   // let pending writes land
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var out: [MetricEvent] = []
        let cutoff = since?.timeIntervalSince1970 ?? 0
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where file.lastPathComponent.hasPrefix("events-") && file.pathExtension == "jsonl" {
            out += Self.parse(file, after: cutoff)
        }
        return out.sorted { $0.date < $1.date }
    }

    /// Events in one JSON-lines file at or after `after` (seconds since 1970).
    static func parse(_ file: URL, after: Double = 0) -> [MetricEvent] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        var out: [MetricEvent] = []
        for line in data.split(separator: 0x0A) {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let t = obj["t"] as? Double, t >= after,
                  let type = obj["type"] as? String else { continue }
            out.append(MetricEvent(type: type, date: Date(timeIntervalSince1970: t), fields: obj))
        }
        return out
    }

    func clear() {
        queue.sync {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for f in files where f.lastPathComponent.hasPrefix("events-") { try? FileManager.default.removeItem(at: f) }
        }
        NotificationCenter.default.post(name: .metricsChanged, object: nil)
    }

    // MARK: Unclean exits

    /// Call at launch: notes a crash if the previous run never reached `markCleanExit`.
    func markLaunch(version: String, model: String, hotkey: Bool) {
        var unclean = false
        if let data = try? Data(contentsOf: runningFile),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            unclean = true
            record("crash", ["startedAt": obj["startedAt"] ?? 0, "version": obj["version"] ?? ""])
        }
        let running: [String: Any] = ["startedAt": Date().timeIntervalSince1970, "version": version]
        if let data = try? JSONSerialization.data(withJSONObject: running) { try? data.write(to: runningFile) }
        record("launch", ["version": version, "model": model, "hotkey": hotkey, "uncleanExit": unclean])
    }

    func markCleanExit() {
        queue.sync {}
        try? FileManager.default.removeItem(at: runningFile)
    }
}

struct MetricEvent {
    let type: String
    let date: Date
    let fields: [String: Any]

    func int(_ k: String) -> Int? { (fields[k] as? NSNumber)?.intValue }
    func double(_ k: String) -> Double? { (fields[k] as? NSNumber)?.doubleValue }
    func string(_ k: String) -> String? { fields[k] as? String }
    func bool(_ k: String) -> Bool { (fields[k] as? NSNumber)?.boolValue ?? false }
}

extension Notification.Name {
    static let metricsChanged = Notification.Name("ContextLens.metricsChanged")
}

/// Token counts from one API call, read from the stream's message_start and message_delta.
struct Usage {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0, webSearches = 0

    var fields: [String: Any] {
        ["inTok": input, "outTok": output, "cacheReadTok": cacheRead, "cacheWriteTok": cacheWrite, "webSearches": webSearches]
    }
}

/// List prices (USD) for the Claude API, per million tokens; used to estimate spend.
/// Source: Anthropic's model table, checked 2026-12-07. Web search: $10 per 1,000 searches.
enum Pricing {
    static func perMillion(_ model: String) -> (input: Double, output: Double)? {
        let m = model.lowercased()
        if m.contains("haiku-5-5") { return (0.10, 0.50) }
        if m.contains("haiku-4-5") { return (1, 5) }
        if m.contains("sonnet-5-5") || m.contains("sonnet-5") { return (2, 10) }
        if m.contains("sonnet-4-6") { return (3, 15) }
        if m.contains("opus-5-5") { return (4, 20) }
        if m.contains("opus") { return (5, 25) }
        if m.contains("fable-5-2") || m.contains("mythos-5-2") { return (8, 40) }
        if m.contains("fable") || m.contains("mythos") { return (10, 50) }
        return nil
    }

    /// Estimated cost of one call. Cache reads bill at 0.1× input, cache writes at 1.25×.
    static func cost(model: String, usage u: Usage) -> Double {
        let search = Double(u.webSearches) * 0.01
        guard let p = perMillion(model) else { return search }
        let tokens = Double(u.input) * p.input + Double(u.cacheRead) * p.input * 0.1
            + Double(u.cacheWrite) * p.input * 1.25 + Double(u.output) * p.output
        return tokens / 1_000_000 + search
    }
}
