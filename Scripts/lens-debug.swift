// Drives Context Lens's debug hooks (see Sources/ContextLens/Debug.swift).
// Enable once: defaults write com.jeet.ContextLens debugHooks -bool YES (then relaunch the app).
// Usage: lens-debug <command...>   e.g. lens-debug locate com.apple.TextEdit Cognition
//        lens-debug lookup 600 400        (waits up to LENS_TIMEOUT seconds, default 90)
import Foundation

let args = CommandLine.arguments.dropFirst()
guard !args.isEmpty else { print("usage: lens-debug <command...>"); exit(2) }
let line = args.joined(separator: " ")
let result = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Context Lens/debug/result.json")
let sent = Date().timeIntervalSince1970
let timeout = Double(ProcessInfo.processInfo.environment["LENS_TIMEOUT"] ?? "") ?? 90

DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("com.jeet.ContextLens.debug"), object: line, userInfo: nil, deliverImmediately: true)

while Date().timeIntervalSince1970 - sent < timeout {
    if let data = try? Data(contentsOf: result),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let t = obj["time"] as? Double, t >= sent {
        print(String(data: data, encoding: .utf8) ?? "")
        exit(0)
    }
    Thread.sleep(forTimeInterval: 0.25)
}
print("{\"error\": \"timed out\"}")
exit(1)
