import CryptoKit
import Foundation

/// `ContextLens --eval <cases.json> <out.json> <model> [runs]`: asks a model (an Ollama one, or claude-…) the lookups and underline
/// passages in the file, with the app's own prompts, and writes what it said and how long it took.
/// Answers already in <out.json> are kept and not asked again, unless the case has changed: so a Claude result is paid for once.
/// Delete a result from the file to ask again. Benchmark/score.py scores it. No screen, settings or health metrics are touched.
@MainActor
enum ModelEval {
    static func run(cases: String, out: String, model: String, runs: Int) async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: cases))
        guard let set = try JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]] else { return }
        let file = URL(fileURLWithPath: out)
        let old = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any]
        var results = (old?["results"] as? [[String: Any]] ?? []).filter { $0["error"] == nil }
        func save() throws {
            try JSONSerialization.data(withJSONObject: ["model": model, "results": results],
                                       options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: file)
        }
        /// Changes when the case does.
        func fingerprint(_ c: [String: Any]) -> String {
            let asked = c.filter { !["tests", "title", "facts", "not", "rows", "want", "avoid"].contains($0.key) }   // not how it's scored
            let d = (try? JSONSerialization.data(withJSONObject: asked, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return SHA256.hash(data: d).prefix(4).map { String(format: "%02x", $0) }.joined()
        }
        func known(_ c: [String: Any], _ n: Int) -> Bool {
            let id = c["id"] as? String, f = fingerprint(c)
            results.removeAll { $0["id"] as? String == id && $0["case"] as? String != f }
            return results.contains { $0["id"] as? String == id && $0["run"] as? Int == n }
        }
        let all = (set["lookups"] ?? []) + (set["underlines"] ?? [])
        let todo = (0..<runs).reduce(0) { sum, n in sum + all.filter { !known($0, n) }.count }
        print("\(todo) to ask \(model), \(all.count * runs - todo) already answered")
        let prompt = SHA256.hash(data: Data(Prompt.system.replacingOccurrences(of: #"\d{4}-\d\d-\d\d"#, with: "", options: .regularExpression).utf8))
            .prefix(4).map { String(format: "%02x", $0) }.joined()
        let today = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        // As in the app: the card model searches the web, and Claude underlines come from TermFinder.model.
        let isClaude = model.hasPrefix("claude-"), key = AppSettings.shared.apiKey ?? ""
        let cards: any LLMClient = isClaude ? ClaudeClient(apiKey: key, model: model, webSearch: true) : OllamaClient(model: model, webSearch: true)
        let termFinder: any LLMClient = isClaude ? ClaudeClient(apiKey: key, model: TermFinder.model, webSearch: false) : OllamaClient(model: model, webSearch: false)
        for n in 0..<runs {
            for c in set["lookups"] ?? [] where !known(c, n) {
                var ctx = CapturedContext()
                ctx.appName = "Safari"
                // A picture-only case gives the model the screenshot and no text, as when an app's text can't be read.
                if c["picture"] as? Bool != true {
                    ctx.hoveredWord = c["word"] as? String
                    ctx.selection = c["selection"] as? String
                    ctx.hoveredSentence = c["sentence"] as? String
                    ctx.pageText = (c["page"] ?? c["sentence"]) as? String
                    ctx.windowTitle = c["window"] as? String
                    ctx.url = c["url"] as? String
                    if let app = c["app"] as? String { ctx.appName = app }
                }
                let shot = URL(fileURLWithPath: cases).deletingLastPathComponent().appendingPathComponent("shots/\(c["id"] ?? "").jpg")
                ctx.screenshotJPEG = try? Data(contentsOf: shot)   // made by Benchmark/shots.swift
                var r: [String: Any] = ["kind": "lookup", "id": c["id"] ?? "", "run": n, "case": fingerprint(c), "prompt": prompt, "date": today]
                let t0 = Date()
                var text = "", urls: [String] = [], first = -1.0, searched = false
                do {
                    try await cards.stream(
                        system: Prompt.system, messages: [["role": "user", "content": Prompt.userContent(for: ctx)]], overrides: [:]) { e in
                        switch e {
                        case .text(let s): text += s; if first < 0 { first = Date().timeIntervalSince(t0) }
                        case .searching: text = ""; first = -1; searched = true
                        case .citation(let u, _): urls.append(u)
                        case .usage(let u): r["usage"] = ["input": u.input, "output": u.output, "searches": u.webSearches]
                        case .searchResult(let u, _): urls.append(u)
                        default: break
                        }
                    }
                } catch { r["error"] = error.localizedDescription }
                r.merge(["text": text, "sources": urls, "searched": searched, "first": first, "total": Date().timeIntervalSince(t0)]) { $1 }
                results.append(r)
                try save()
            }
            for c in set["underlines"] ?? [] where !known(c, n) {
                guard let page = c["text"] as? String else { continue }
                var r: [String: Any] = ["kind": "underline", "id": c["id"] ?? "", "run": n, "case": fingerprint(c), "prompt": prompt, "date": today]
                let t0 = Date()
                var terms: [[String]] = []
                let parser = TermFinder.LineParser(text: page) { terms.append([$0.text, $0.kind, $0.gloss]) }
                do {
                    try await termFinder.stream(
                        // The passages are far shorter than a page, so the app's per-page limit would rule out terms the test wants.
                        system: TermFinder.system(limit: max(12, TermFinder.limit(for: page.count))),
                        messages: [["role": "user", "content": "App: Safari\n\nVisible text:\n\"\"\"\n\(page)\n\"\"\""]],
                        overrides: ["max_tokens": 1800, "thinking": ["type": "disabled"], "output_config": ["effort": "low"]]) { e in
                        if case .text(let s) = e { parser.feed(s) }
                    }
                } catch { r["error"] = error.localizedDescription }
                parser.flush()
                r.merge(["terms": terms, "total": Date().timeIntervalSince(t0)]) { $1 }
                results.append(r)
                try save()
            }
        }
        try save()
    }
}
