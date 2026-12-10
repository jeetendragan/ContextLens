import Foundation

enum StreamEvent {
    case text(String)
    case searching
    case citation(url: String, title: String)
    /// A page the web search returned (used as sources when the answer cites nothing).
    case searchResult(url: String, title: String)
    case stopped(reason: String)
    /// Token counts so far (sent after message_start and again with the final message_delta).
    case usage(Usage)
}

struct ClaudeError: LocalizedError {
    let message: String
    /// HTTP status, when the API answered with an error.
    var status: Int? = nil
    /// The API's error type ("rate_limit_error", "overloaded_error", …), when it gave one.
    var type: String? = nil
    var errorDescription: String? { message }

    /// A short bucket for the health dashboard: auth, rate_limit, overloaded, server, bad_request, stream, network, other.
    static func kind(of error: Error) -> String {
        if let e = error as? ClaudeError {
            switch (e.status, e.type) {
            case (401, _), (403, _), (_, "authentication_error"), (_, "permission_error"): return "auth"
            case (429, _), (_, "rate_limit_error"): return "rate_limit"
            case (529, _), (_, "overloaded_error"): return "overloaded"
            case (let s?, _) where s >= 500: return "server"
            case (let s?, _) where s >= 400: return "bad_request"
            case (nil, _): return "stream"
            default: return "other"
            }
        }
        if let u = error as? URLError {
            return u.code == .timedOut ? "timeout" : "network"
        }
        return "other"
    }
}

/// Minimal streaming client for the Claude Messages API, with the server-side web search tool.
struct ClaudeClient: LLMClient {
    let apiKey: String
    let model: String
    let webSearch: Bool

    func stream(system: String,
                messages: [[String: Any]],
                overrides: [String: Any],
                onEvent: @escaping @MainActor (StreamEvent) -> Void) async throws {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")

        var body: [String: Any] = [
            "model": model,
            // Newer models think by default and thinking counts toward max_tokens,
            // so leave plenty of room. Low effort keeps the lookup fast.
            "max_tokens": 4096,
            "output_config": ["effort": "low"],
            "system": system,
            "messages": messages,
            "stream": true,
        ]
        body.merge(overrides) { _, new in new }
        if webSearch {
            body["tools"] = [["type": Self.webSearchType(for: model), "name": "web_search", "max_uses": 3]]
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var data = Data()
            for try await b in bytes {
                data.append(b)
                if data.count > 20_000 { break }
            }
            let type = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
                .flatMap { $0["error"] as? [String: Any] }?["type"] as? String
            throw ClaudeError(message: Self.describe(status: http.statusCode, body: data), status: http.statusCode, type: type)
        }

        var usage = Usage()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let d = payload.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            switch type {
            case "message_start":
                if let u = (obj["message"] as? [String: Any])?["usage"] as? [String: Any] {
                    Self.merge(u, into: &usage)
                    await onEvent(.usage(usage))
                }
            case "content_block_start":
                let block = obj["content_block"] as? [String: Any]
                if block?["type"] as? String == "server_tool_use" {
                    await onEvent(.searching)
                }
                if block?["type"] as? String == "web_search_tool_result",
                   let results = block?["content"] as? [[String: Any]] {
                    for r in results {
                        if let url = r["url"] as? String {
                            await onEvent(.searchResult(url: url, title: (r["title"] as? String) ?? url))
                        }
                    }
                }
            case "content_block_delta":
                guard let delta = obj["delta"] as? [String: Any] else { continue }
                switch delta["type"] as? String {
                case "text_delta":
                    if let t = delta["text"] as? String { await onEvent(.text(t)) }
                case "citations_delta":
                    if let c = delta["citation"] as? [String: Any], let url = c["url"] as? String {
                        await onEvent(.citation(url: url, title: (c["title"] as? String) ?? url))
                    }
                default:
                    break
                }
            case "message_delta":
                if let u = obj["usage"] as? [String: Any] {
                    Self.merge(u, into: &usage)
                    await onEvent(.usage(usage))
                }
                if let d = obj["delta"] as? [String: Any], let reason = d["stop_reason"] as? String {
                    await onEvent(.stopped(reason: reason))
                }
            case "error":
                let e = obj["error"] as? [String: Any]
                throw ClaudeError(message: (e?["message"] as? String) ?? "The response stream failed.",
                                  type: e?["type"] as? String)
            default:
                break
            }
        }
    }

    /// Usage counts in message_delta are cumulative, so keep the larger value of each.
    private static func merge(_ u: [String: Any], into usage: inout Usage) {
        func n(_ k: String) -> Int { (u[k] as? NSNumber)?.intValue ?? 0 }
        usage.input = max(usage.input, n("input_tokens"))
        usage.output = max(usage.output, n("output_tokens"))
        usage.cacheRead = max(usage.cacheRead, n("cache_read_input_tokens"))
        usage.cacheWrite = max(usage.cacheWrite, n("cache_creation_input_tokens"))
        if let s = (u["server_tool_use"] as? [String: Any])?["web_search_requests"] as? NSNumber {
            usage.webSearches = max(usage.webSearches, s.intValue)
        }
    }

    /// Dynamic-filtering web search on Opus/Sonnet; the basic variant elsewhere (Haiku).
    static func webSearchType(for model: String) -> String {
        model.contains("opus") || model.contains("sonnet") || model.contains("fable")
            ? "web_search_20260209" : "web_search_20250305"
    }

    private static func describe(status: Int, body: Data) -> String {
        let apiMessage = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])
            .flatMap { $0["error"] as? [String: Any] }
            .flatMap { $0["message"] as? String }
        switch status {
        case 401: return "Invalid API key. Update it in Settings (menu bar icon → Settings…)."
        case 429: return "Rate limited by the API. Try again in a moment."
        default: return "API error \(status): \(apiMessage ?? "unknown error")"
        }
    }
}
