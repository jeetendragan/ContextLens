import AppKit
import ApplicationServices

/// Test hooks for driving lookups from a script, without moving the pointer or pressing the hotkey.
/// Off unless `defaults write com.jeet.ContextLens debugHooks -bool YES`.
///
/// Post the distributed notification "com.jeet.ContextLens.debug" whose object is a command line:
///   locate <bundle-id> <text>      write the screen point of <text> in that app's front window
///   select <bundle-id> <text>      select <text> in that app (text views only), then locate it
///   lookup <x> <y> [bundle-id]     run a full lookup at (x, y), top-left screen coordinates;
///                                  with a bundle id, refuse unless that app's window is what's at (x, y)
///   capture <x> <y> [bundle-id]    capture only (no Claude call)
///   probe <x> <y>                  describe the accessibility element at (x, y) and its ancestors
///   enhance <bundle-id> <0|1>      set AXEnhancedUserInterface on an app (experiment)
///   closeall                       close every card and preview
/// Every command writes ~/Library/Application Support/Context Lens/debug/result.json when it is done.
/// `Scripts/lens-debug.swift` wraps this.
@MainActor
enum DebugHarness {
    static let name = Notification.Name("com.jeet.ContextLens.debug")
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "debugHooks") }

    static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Context Lens/debug", isDirectory: true)
    }

    private static weak var lens: LensController?

    static func install(lens: LensController) {
        guard enabled else { return }
        self.lens = lens
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { note in
            let line = note.object as? String ?? ""
            MainActor.assumeIsolated { handle(line) }
        }
        lensLog.notice("debug hooks on")
    }

    private static func handle(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard let cmd = parts.first else { return }
        lensLog.notice("debug: \(line, privacy: .public)")
        switch cmd {
        case "locate", "select":
            guard parts.count == 3 else { return write(["error": "usage: \(cmd) <bundle-id> <text>"]) }
            let bundle = parts[1], text = parts[2], doSelect = cmd == "select"
            NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.activate()
            Task.detached {
                usleep(500_000)
                let r = DebugAX.locate(bundle: bundle, text: text, select: doSelect)
                await MainActor.run { write(r) }
            }
        case "lookup", "capture":
            let rest = parts.count == 3 ? parts[2].split(separator: " ").map(String.init) : []
            guard parts.count == 3, let x = Double(parts[1]), let y = Double(rest[0]) else {
                return write(["error": "usage: \(cmd) <x> <y> [bundle-id]"])
            }
            let point = CGPoint(x: x, y: y)
            if rest.count > 1 {
                let owner = DebugAX.bundleAt(point)
                guard owner == rest[1] else {
                    return write(["error": "covered", "at": owner ?? "nothing"])
                }
            }
            lens?.trigger(at: point, captureOnly: cmd == "capture", openSettings: {})
        case "probe":
            guard parts.count == 3, let x = Double(parts[1]), let y = Double(parts[2]) else { return }
            Task.detached {
                let r = DebugAX.probe(CGPoint(x: x, y: y))
                await MainActor.run { write(r) }
            }
        case "enhance":
            guard parts.count == 3, let app = NSRunningApplication.runningApplications(withBundleIdentifier: parts[1]).first
            else { return }
            let r = AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                                 "AXEnhancedUserInterface" as CFString,
                                                 (parts[2] == "1" ? kCFBooleanTrue : kCFBooleanFalse)!)
            write(["result": r.rawValue])
        case "source", "presstab":
            // source <bundle-id>: the window / tab Context Lens sees in front in that app, and its tabs.
            // presstab <bundle-id> <index>: switch to that tab (AXPress), then report the source.
            let rest = parts.dropFirst().joined(separator: " ").split(separator: " ").map(String.init)
            guard let bundle = rest.first,
                  let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first
            else { return write(["error": "usage: \(cmd) <bundle-id> [index]"]) }
            let pid = app.processIdentifier
            let index = rest.count > 1 ? Int(rest[1]) : nil
            let before = lens?.sourceDebug() ?? [:]
            Task.detached {
                var r: [String: Any] = [:]
                let k0 = SourceTracker.current(pid: pid)
                if cmd == "presstab", let index, let w = k0.window, let strip = SourceTracker.tabStrip(in: w) {
                    let tabs = SourceTracker.tabButtons(of: strip)
                    if index < tabs.count {
                        r["press"] = AXUIElementPerformAction(tabs[index], kAXPressAction as CFString).rawValue
                        usleep(700_000)
                    }
                }
                let k = SourceTracker.current(pid: pid)
                r["source"] = k.description
                r["sameAsBefore"] = k.matches(k0)
                if let w = k.window, let strip = SourceTracker.tabStrip(in: w) {
                    r["strip"] = AX.role(strip) ?? "-"
                    r["tabs"] = SourceTracker.tabButtons(of: strip).map {
                        "\(AX.role($0) ?? "-")/\(AX.string($0, kAXSubroleAttribute) ?? "-") \(SourceTracker.tabTitle($0) ?? "-")"
                    }
                }
                usleep(600_000)
                let after = await MainActor.run { lens?.sourceDebug() ?? [:] }
                r["cardsBefore"] = before
                r["cards"] = after
                let result = r
                await MainActor.run { write(result) }
            }
        case "tree", "closewin", "press":
            // tree <bundle-id>: the front window's accessibility tree outside web content (roles, titles).
            // closewin <bundle-id>: press the front window's close button.
            guard parts.count >= 2,
                  let app = NSRunningApplication.runningApplications(withBundleIdentifier: parts[1]).first
            else { return write(["error": "usage: \(cmd) <bundle-id>"]) }
            let pid = app.processIdentifier
            Task.detached {
                let appEl = AXUIElementCreateApplication(pid)
                guard let w = AX.element(appEl, kAXFocusedWindowAttribute) else {
                    return await MainActor.run { write(["error": "no window"]) }
                }
                if cmd == "closewin" {
                    let r = AX.element(w, kAXCloseButtonAttribute).map {
                        AXUIElementPerformAction($0, kAXPressAction as CFString).rawValue
                    } ?? -1
                    return await MainActor.run { write(["closed": r]) }
                }
                if cmd == "press" {
                    // press <bundle-id> <label>: press the first button outside web content with that title/description.
                    let label = parts.count == 3 ? parts[2] : ""
                    var queue = [w]
                    while !queue.isEmpty {
                        let el = queue.removeFirst()
                        if AX.role(el) == "AXWebArea" { continue }
                        let t = AX.string(el, kAXTitleAttribute) ?? ""
                        let d = AX.string(el, kAXDescriptionAttribute) ?? ""
                        if AX.role(el) == "AXButton", t == label || d == label {
                            let r = AXUIElementPerformAction(el, kAXPressAction as CFString).rawValue
                            return await MainActor.run { write(["pressed": r]) }
                        }
                        queue += AX.children(el)
                    }
                    return await MainActor.run { write(["error": "not found"]) }
                }
                var lines: [String] = []
                func walk(_ el: AXUIElement, _ d: Int) {
                    guard d < 9, lines.count < 300 else { return }
                    let role = AX.role(el) ?? "-"
                    let t = AX.string(el, kAXTitleAttribute) ?? AX.string(el, kAXDescriptionAttribute) ?? ""
                    let v = (AX.raw(el, kAXValueAttribute) as? NSNumber).map { " v=\($0)" } ?? ""
                    lines.append(String(repeating: "  ", count: d) + "\(role)/\(AX.string(el, kAXSubroleAttribute) ?? "-") \(t.prefix(50))\(v)")
                    if role == "AXWebArea" { return }
                    for c in AX.children(el) { walk(c, d + 1) }
                }
                walk(w, 0)
                let result = lines
                await MainActor.run { write(["tree": result]) }
            }
        case "closeall":
            lens?.closeAll()
            write(["ok": true])
        default:
            write(["error": "unknown command \(cmd)"])
        }
    }

    /// Called by the lens controller when a debug-triggered lookup ends.
    static func report(_ ctx: CapturedContext?, outcome: String, card: LensViewModel? = nil, preview: URL? = nil) {
        var r: [String: Any] = ["outcome": outcome]
        if let ctx {
            r["capture"] = [
                "app": ctx.appName, "window": ctx.windowTitle ?? NSNull(), "url": ctx.url ?? NSNull(),
                "selection": ctx.selection ?? NSNull(), "word": ctx.hoveredWord ?? NSNull(),
                "sentence": ctx.hoveredSentence ?? NSNull(),
                "element": ctx.elementText.map { String($0.prefix(400)) } ?? NSNull(),
                "pageChars": ctx.pageText?.count ?? 0, "wordSource": ctx.wordSource, "link": ctx.linkURL?.absoluteString ?? NSNull(),
            ] as [String: Any]
        }
        if let card {
            r["markdown"] = card.copyText
            r["error"] = card.error ?? NSNull()
            r["sources"] = card.sources.map { $0.url }
            r["summary"] = card.contextSummary
        }
        if let preview { r["preview"] = preview.absoluteString }
        write(r)
    }

    private static func write(_ dict: [String: Any]) {
        var d = dict
        d["time"] = Date().timeIntervalSince1970
        guard let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: dir.appendingPathComponent("result.json"), options: .atomic)
    }
}

/// Finding text on screen through accessibility, for the debug harness.
enum DebugAX {
    nonisolated(unsafe) static var lastHow = ""
    static func probe(_ p: CGPoint) -> [String: Any] {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
              var el = hit else { return ["error": "no element"] }
        var chain: [[String: Any]] = []
        var pt = p
        let axPoint = AXValueCreate(.cgPoint, &pt)!
        for _ in 0..<6 {
            var markerWord = "-"
            if let m = AX.param(el, "AXTextMarkerForPosition", axPoint) {
                markerWord = "marker"
                if let r = AX.param(el, "AXRightWordTextMarkerRangeForTextMarker", m) {
                    markerWord = (AX.param(el, "AXStringForTextMarkerRange", r) as? String) ?? "range-no-string"
                } else { markerWord = "no-word-range" }
            }
            var b0 = "-"
            var cf = CFRange(location: 0, length: 3)
            if let rv = AXValueCreate(.cfRange, &cf), let b = AX.param(el, kAXBoundsForRangeParameterizedAttribute, rv),
               CFGetTypeID(b) == AXValueGetTypeID() {
                var rect = CGRect.zero
                AXValueGetValue(b as! AXValue, .cgRect, &rect)
                b0 = "\(rect)"
            }
            var fr = "-"
            if let pv = AX.raw(el, kAXPositionAttribute), let sv = AX.raw(el, kAXSizeAttribute) {
                var pos = CGPoint.zero, size = CGSize.zero
                AXValueGetValue(pv as! AXValue, .cgPoint, &pos); AXValueGetValue(sv as! AXValue, .cgSize, &size)
                fr = "\(CGRect(origin: pos, size: size))"
            }
            var names: CFArray?, pnames: CFArray?
            AXUIElementCopyAttributeNames(el, &names)
            AXUIElementCopyParameterizedAttributeNames(el, &pnames)
            chain.append([
                "role": AX.role(el) ?? "?", "subrole": AX.string(el, kAXSubroleAttribute) ?? "",
                "value": String((AX.text(of: el) ?? "").prefix(120)),
                "children": AX.children(el).count, "markerWord": markerWord, "bounds03": b0, "frame": fr,
                "attrs": (names as? [String]) ?? [], "params": (pnames as? [String]) ?? [],
            ])
            guard let parent = AX.element(el, kAXParentAttribute) else { break }
            el = parent
        }
        return ["chain": chain]
    }

    private static func markerBounds(of range: NSRange, in el: AXUIElement) -> CGRect? {
        var web: AXUIElement? = el
        while let w = web, AX.role(w) != "AXWebArea" { web = AX.element(w, kAXParentAttribute) }
        guard let area = web,
              let elRange = AX.param(el, "AXTextMarkerRangeForUIElement", el),
              let start = AX.param(area, "AXStartTextMarkerForTextMarkerRange", elRange),
              let base = (AX.param(area, "AXIndexForTextMarker", start) as? NSNumber)?.intValue,
              let m1 = AX.param(area, "AXTextMarkerForIndex", NSNumber(value: base + range.location)),
              let m2 = AX.param(area, "AXTextMarkerForIndex", NSNumber(value: base + range.location + range.length)),
              let tr = AX.param(area, "AXTextMarkerRangeForUnorderedTextMarkers", [m1, m2] as CFArray),
              let b = AX.param(area, "AXBoundsForTextMarkerRange", tr), CFGetTypeID(b) == AXValueGetTypeID()
        else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(b as! AXValue, .cgRect, &rect), rect.width > 0 else { return nil }
        return rect
    }

    /// The app whose element is at a screen point (top-left coordinates).
    static func bundleAt(_ p: CGPoint) -> String? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
              let el = hit else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    static func locate(bundle: String, text: String, select: Bool) -> [String: Any] {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else {
            return ["error": "\(bundle) is not running"]
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 1.0)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let win = AX.element(axApp, kAXFocusedWindowAttribute) ?? AX.element(axApp, kAXMainWindowAttribute) else {
            return ["error": "no window"]
        }
        var visited = 0
        let deadline = Date().addingTimeInterval(4)
        var queue: [AXUIElement] = [win]
        while !queue.isEmpty, visited < 30_000, Date() < deadline {
            let el = queue.removeFirst()
            visited += 1
            if let value = AX.string(el, kAXValueAttribute), let r = value.range(of: text) {
                let ns = NSRange(r, in: value)
                if select {
                    var cf = CFRange(location: ns.location, length: ns.length)
                    if let v = AXValueCreate(.cfRange, &cf) {
                        AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, v)
                    }
                }
                if let p = point(of: ns, in: el, total: (value as NSString).length) {
                    var frame: [Double] = []
                    if let pv = AX.raw(el, kAXPositionAttribute), let sv = AX.raw(el, kAXSizeAttribute) {
                        var pos = CGPoint.zero, size = CGSize.zero
                        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
                        AXValueGetValue(sv as! AXValue, .cgSize, &size)
                        frame = [pos.x, pos.y, size.width, size.height]
                    }
                    return ["x": p.x, "y": p.y, "role": AX.role(el) ?? "?", "visited": visited, "frame": frame,
                            "how": lastHow]
                }
            }
            queue.append(contentsOf: AX.children(el))
        }
        return ["error": "text not found", "visited": visited]
    }

    private static func point(of range: NSRange, in el: AXUIElement, total: Int) -> CGPoint? {
        var cf = CFRange(location: range.location, length: range.length)
        if let v = AXValueCreate(.cfRange, &cf),
           let b = AX.param(el, kAXBoundsForRangeParameterizedAttribute, v), CFGetTypeID(b) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(b as! AXValue, .cgRect, &rect), rect.width > 0 {
                lastHow = "bounds"
                return CGPoint(x: rect.midX, y: rect.midY)
            }
        }
        // Web content (Chrome): go through text markers on the page.
        if let r = markerBounds(of: range, in: el) { lastHow = "markers"; return CGPoint(x: r.midX, y: r.midY) }
        lastHow = "estimate"
        // No per-character bounds: estimate along a single-line element.
        guard let pv = AX.raw(el, kAXPositionAttribute), let sv = AX.raw(el, kAXSizeAttribute) else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
        guard size.width > 0 else { return nil }
        let frac = (Double(range.location) + Double(range.length) / 2) / Double(max(total, 1))
        return CGPoint(x: pos.x + size.width * frac, y: pos.y + size.height / 2)
    }
}
