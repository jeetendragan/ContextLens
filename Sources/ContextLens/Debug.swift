import AppKit
import ScreenCaptureKit
import SwiftUI
import Carbon.HIToolbox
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
///   highlight <bundle-id>          underline terms in that app's front window (as if the shortcut were held)
///   hltext <bundle-id>             only read the window's visible text (no Claude call)
///   hlopen <term>                  open the card for an underlined term (as if hovered)
///   hloff                          clear the underlines
///   voicefile <path> [ask|hints:A,B] transcribe an audio file as a spoken follow-up (with "ask": send it on the top card)
///   closewin                       close the settings window
///   demo <0|1>                     1: don't count what follows in the health metrics
///   appshot <x> <y> <w> <h> <bundle>  PNG of that app's windows and our cards only, to debug/shot.png
///   rec <x> <y> <w> <h> <bundle>   record the same thing to debug/rec.mp4 until "recstop"
///   ask <question>                 ask a follow-up on the top card
///   topcard                        the top card's frame (top-left coordinates)
///   presskey <ms>                  press the shortcut for <ms> milliseconds (synthetic key events)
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
    private static weak var highlighter: TermHighlighter?

    static func install(lens: LensController, highlighter: TermHighlighter) {
        guard enabled else { return }
        self.lens = lens
        self.highlighter = highlighter
        highlighter.onReport = { r, marks in reportHighlight(r, marks) }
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
        case "dragcard":
            // dragcard <dx> <dy> [card|preview]: drag the top card (or preview) by its header with a real pointer, then report how far it moved.
            let a = parts.dropFirst().joined(separator: " ").split(separator: " ").map(String.init)
            guard a.count >= 2, let dx = Double(a[0]), let dy = Double(a[1]),
                  let panel = a.count > 2 && a[2] == "preview" ? lens?.debugTopPreview()?.panel : lens?.debugTopCard()?.panel,
                  let h = NSScreen.screens.first?.frame.maxY
            else { return write(["error": "usage: dragcard <dx> <dy>, with a card open"]) }
            let before = panel.frame.origin
            let home = CGEvent(source: nil)?.location ?? .zero
            let start = CGPoint(x: panel.frame.minX + 120, y: h - panel.frame.maxY + 20)
            Task.detached {
                func post(_ t: CGEventType, _ p: CGPoint) {
                    CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                    usleep(30_000)
                }
                post(.mouseMoved, start)
                post(.leftMouseDown, start)
                for i in 1...10 { post(.leftMouseDragged, CGPoint(x: start.x + dx * Double(i) / 10, y: start.y + dy * Double(i) / 10)) }
                post(.leftMouseUp, CGPoint(x: start.x + dx, y: start.y + dy))
                post(.mouseMoved, home)
                usleep(200_000)
                await MainActor.run {
                    write(["movedRight": panel.frame.origin.x - before.x, "movedDown": before.y - panel.frame.origin.y,
                           "visible": panel.isVisible])
                }
            }
        case "cardpreview":
            // cardpreview <url>: open a page beside the top card, like clicking a citation.
            if parts.count > 1, let u = URL(string: parts.dropFirst().joined(separator: " ")) { lens?.debugPreviewFromTopCard(u) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { write(["stack": lens?.stackSummary() ?? []]) }
        case "esc":
            // esc: what the Esc key does (close the top layer), then the stack that's left.
            lens?.closeTop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { write(["stack": lens?.stackSummary() ?? []]) }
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
        case "highlight", "hltext":
            guard parts.count >= 2, let app = NSRunningApplication.runningApplications(withBundleIdentifier: parts[1]).first
            else { return write(["error": "usage: \(cmd) <running bundle-id>"]) }
            let pid = app.processIdentifier
            if cmd == "highlight" {
                highlighter?.start(pid: pid, openSettings: {})
                return
            }
            Task.detached {
                let t0 = Date()
                let st = ScreenTextReader.read(pid: pid)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                let r: [String: Any] = [
                    "ms": ms, "blocks": st?.blocks.count ?? -1, "nodes": st?.nodes ?? 0,
                    "url": st?.url ?? NSNull(), "title": st?.windowTitle ?? NSNull(),
                    "clip": st.map { "\($0.clip)" } ?? "-",
                    "text": String((st?.joined ?? "").prefix(3000)),
                ]
                await MainActor.run { write(r) }
            }
        case "hlopen":
            guard parts.count >= 2, let h = highlighter else { return }
            let term = parts.dropFirst().joined(separator: " ")
            h.onCardDone = { vm in
                write(["outcome": "card", "term": term, "markdown": vm.copyText, "error": vm.error ?? NSNull(),
                       "summary": vm.contextSummary])
            }
            h.open(term)
        case "axtree":
            // axtree <bundle> <text>: dump the subtree of the parent of the element whose value holds <text>.
            guard parts.count == 3, let app = NSRunningApplication.runningApplications(withBundleIdentifier: parts[1]).first else { return }
            let needle = parts[2]
            Task.detached {
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                var lines: [String] = []
                guard let win = AX.element(ax, kAXFocusedWindowAttribute) ?? AX.element(ax, kAXMainWindowAttribute) else {
                    await MainActor.run { write(["error": "no window"]) }
                    return
                }
                var queue = [win]
                var found: AXUIElement?
                var n = 0
                let deadline = Date().addingTimeInterval(8)
                while !queue.isEmpty, n < 6000, Date() < deadline {
                    let el = queue.removeFirst(); n += 1
                    if AX.role(el) == "AXStaticText", let v = AX.string(el, kAXValueAttribute), v.contains(needle) { found = el; break }
                    queue.append(contentsOf: AX.children(el))
                }
                var root = found
                for _ in 0..<3 { if let r = root, let p = AX.element(r, kAXParentAttribute) { root = p } }
                func dump(_ el: AXUIElement, _ d: Int) {
                    guard lines.count < 200 else { return }
                    let f = AXGeom.frame(of: el).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "-"
                    lines.append(String(repeating: "  ", count: d) + "\(AX.role(el) ?? "?") v=\((AX.string(el, kAXValueAttribute) ?? "").prefix(50)) t=\((AX.string(el, kAXTitleAttribute) ?? "").prefix(40)) d=\((AX.string(el, kAXDescriptionAttribute) ?? "").prefix(40)) [\(f)]")
                    for k in AX.children(el) { dump(k, d + 1) }
                }
                if let root { dump(root, 0) }
                let out = lines, ok = found != nil, visited = n
                await MainActor.run { write(["tree": out, "found": ok, "visited": visited]) }
            }
        case "hlprobe":
            // hlprobe <bundle> <term>: how each way of measuring the term's position answers.
            guard parts.count == 3, let app = NSRunningApplication.runningApplications(withBundleIdentifier: parts[1]).first else { return }
            let term = parts[2]
            Task.detached {
                guard let st = ScreenTextReader.read(pid: app.processIdentifier) else {
                    await MainActor.run { write(["error": "no text"]) }
                    return
                }
                var out: [String: Any] = ["blocks": st.blocks.count, "clip": "\(st.clip)", "webArea": st.webArea != nil]
                if let i = st.blocks.firstIndex(where: { $0.text.contains(term) }) {
                    let b = st.blocks[i]
                    let r = (b.text as NSString).range(of: term)
                    var cf = CFRange(location: b.offset + r.location, length: r.length)
                    let rv = AXValueCreate(.cfRange, &cf)!
                    var attrs: CFArray?
                    AXUIElementCopyParameterizedAttributeNames(b.element, &attrs)
                    out["block"] = b.text
                    out["role"] = AX.role(b.element) ?? "?"
                    out["frame"] = "\(b.frame)"
                    out["params"] = (attrs as? [String]) ?? []
                    out["boundsForRange"] = AXGeom.rect(AX.param(b.element, kAXBoundsForRangeParameterizedAttribute, rv)).map { "\($0)" } ?? "nil"
                    if let area = st.webArea {
                        out["markerBounds"] = TermLocator.markerBounds(of: r, in: b.element, area: area).map { "\($0)" } ?? "nil"
                        out["elRange"] = AX.param(b.element, "AXTextMarkerRangeForUIElement", b.element) != nil
                    }
                    let w = TermLocator.walkedMarkerBounds(of: r, in: b.element, frame: b.frame, expected: term)
                    out["walked"] = "\(w.0.map { "\($0)" } ?? "nil") got=\(w.1 ?? "nil")"
                    if let area = st.webArea, let er = AX.param(b.element, "AXTextMarkerRangeForUIElement", b.element) {
                        out["elRangeBounds"] = AXGeom.rect(AX.param(b.element, "AXBoundsForTextMarkerRange", er)).map { "\($0)" } ?? "nil"
                        out["elRangeBoundsArea"] = AXGeom.rect(AX.param(area, "AXBoundsForTextMarkerRange", er)).map { "\($0)" } ?? "nil"
                        out["elRangeString"] = (AX.param(area, "AXStringForTextMarkerRange", er) as? String) ?? "nil"
                        let st1 = AX.param(area, "AXStartTextMarkerForTextMarkerRange", er)
                        out["areaStart"] = st1 != nil
                        out["areaIndex"] = st1.flatMap { AX.param(area, "AXIndexForTextMarker", $0) as? NSNumber }?.intValue ?? -1
                        var ap: CFArray?
                        AXUIElementCopyParameterizedAttributeNames(area, &ap)
                        out["areaParams"] = ((ap as? [String]) ?? []).filter { $0.contains("Index") || $0.contains("Start") }
                    }
                    out["locate"] = TermLocator.locate(term, in: st).map { "\($0.rects)" } ?? "nil"
                } else {
                    out["error"] = "term not in any block"
                }
                let o = out
                await MainActor.run { write(o) }
            }
        case "rowscan":
            // rowscan <bundle> <y> <x0> <x1> <step>: the word the page reports at points along a row.
            let a = parts.count == 3 ? parts[2].split(separator: " ").compactMap { Double($0) } : []
            guard a.count == 4, let app = NSRunningApplication.runningApplications(withBundleIdentifier: parts[1]).first else { return }
            Task.detached {
                guard let st = ScreenTextReader.read(pid: app.processIdentifier), let area = st.webArea else { return }
                var rows: [String] = []
                var x = a[1]
                let t0 = Date()
                while x <= a[2] {
                    var p = CGPoint(x: x, y: a[0])
                    let pv = AXValueCreate(.cgPoint, &p)!
                    var word = "-", b = "-"
                    if let m = AX.param(area, "AXTextMarkerForPosition", pv),
                       let r = AX.param(area, "AXRightWordTextMarkerRangeForTextMarker", m) {
                        word = (AX.param(area, "AXStringForTextMarkerRange", r) as? String) ?? "?"
                        b = AXGeom.rect(AX.param(area, "AXBoundsForTextMarkerRange", r)).map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))" } ?? "nil"
                    }
                    rows.append("\(Int(x)): \(word) [\(b)]")
                    x += a[3]
                }
                let out = rows, ms = Int(Date().timeIntervalSince(t0) * 1000)
                await MainActor.run { write(["rows": out, "ms": ms]) }
            }
        case "closewin":
            NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.miniaturizable) }?.performClose(nil)
            write(["ok": true])
        case "settings":
            // settings <section>: show that section in the main window, if it's open.
            NotificationCenter.default.post(name: .showSettingsSection, object: SettingsSection(rawValue: parts.dropFirst().joined(separator: " ")))
            write(["ok": true])
        case "demo":
            Metrics.paused = parts.count > 1 && parts[1] == "1"
            write(["demo": Metrics.paused])
        case "ask":
            lens?.debugTopCard()?.vm.ask(parts.dropFirst().joined(separator: " "))
            write(["ok": true])
        case "topcard":
            guard let card = lens?.debugTopCard() else { return write(["error": "no card"]) }
            let f = card.panel.frame, h = NSScreen.screens[0].frame.maxY
            write(["frame": [f.minX, h - f.maxY, f.width, f.height], "working": card.vm.isWorking, "markdown": card.vm.copyText, "error": card.vm.error ?? NSNull()])
        case "appshot", "rec":
            let a = parts.dropFirst().joined(separator: " ").split(separator: " ").map(String.init)
            let n = a.prefix(4).compactMap(Double.init)
            guard a.count == 5, n.count == 4 else { return write(["error": "usage: \(cmd) <x> <y> <w> <h> <bundle-id>"]) }
            let rect = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
            Task {
                do {
                    let url = dir.appendingPathComponent(cmd == "rec" ? "rec.mp4" : "shot.png")
                    if cmd == "appshot" {
                        try await DebugRecorder.shared.shot(rect, bundle: a[4], to: url)
                    } else if #available(macOS 15.0, *) {
                        try await DebugRecorder.shared.start(rect, bundle: a[4], to: url)
                    }
                    write(["ok": url.path])
                } catch { write(["error": error.localizedDescription]) }
            }
        case "recstop":
            Task {
                do { try await DebugRecorder.shared.stop(); write(["ok": true]) }
                catch { write(["error": error.localizedDescription]) }
            }
        case "shot":
            // shot <x> <y> <w> <h>: PNG of that screen area, our own windows included, to debug/shot.png.
            let a = parts.dropFirst().joined(separator: " ").split(separator: " ").compactMap { Double($0) }
            guard a.count == 4 else { return }
            Task {
                let rect = CGRect(x: a[0], y: a[1], width: a[2], height: a[3])
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(rect.origin) }) else { return }
                    let b = CGDisplayBounds(display.displayID)
                    let filter = SCContentFilter(display: display, excludingWindows: [])
                    let config = SCStreamConfiguration()
                    config.sourceRect = rect.offsetBy(dx: -b.minX, dy: -b.minY)
                    config.width = Int(rect.width * 2); config.height = Int(rect.height * 2)
                    let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    let url = dir.appendingPathComponent("shot.png")
                    try NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url)
                    write(["ok": url.path])
                } catch { write(["error": error.localizedDescription]) }
            }
        case "voicefile":
            // voicefile <audio file> [ask]: transcribe the file with the voice follow-up engine
            // (hints from the top card); with "ask", send the text as that card's follow-up.
            guard parts.count >= 2 else { return write(["error": "usage: voicefile <path> [ask]"]) }
            let path = parts[1], ask = parts.count == 3 && parts[2] == "ask"
            let card = lens?.debugTopCard()
            var hints = card?.vm.voice.hints() ?? []
            if parts.count == 3, parts[2].hasPrefix("hints:") {
                hints = parts[2].dropFirst(6).split(separator: ",").map { String($0) }
            }
            Task {
                do {
                    let r = try await VoiceFollowUp.transcribe(file: URL(fileURLWithPath: path), hints: hints)
                    if ask, let card { card.vm.voice.onQuestion?(r.text) }
                    write(["text": r.text, "engine": r.engine, "prepareMs": r.prepareMs, "finishMs": r.finishMs,
                           "hints": hints, "asked": ask && card != nil,
                           "locale": AppSettings.shared.voiceLocale ?? "system"])
                } catch { write(["error": error.localizedDescription]) }
            }
        case "healthshot":
            // healthshot <events.jsonl> [24h|7d|30d|90d]: render the Health pane from that file to debug/health.png.
            let args = parts.dropFirst().joined(separator: " ").split(separator: " ").map(String.init)
            guard let path = args.first else { return }
            let range: HealthStats.Range = ["24h": .day, "30d": .month, "90d": .quarter][args.count > 1 ? args[1] : ""] ?? .week
            let events = Metrics.parse(URL(fileURLWithPath: path))
            let stats = HealthStats(events: events, range: range, now: events.last?.date ?? Date())
            let renderer = ImageRenderer(content: HealthPane(stats: stats).frame(width: 590).background(Color.white))
            renderer.scale = 2
            let url = dir.appendingPathComponent("health.png")
            if let img = renderer.cgImage {
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url)
            }
            let c = stats.current
            write(["ok": url.path, "events": events.count, "lookups": c.lookups, "ok_cards": c.ok,
                   "success": c.successRate ?? -1, "firstTextP50": c.firstTextP50 ?? -1, "totalP90": c.totalP90 ?? -1,
                   "cost": c.cost, "placement": c.placementRate ?? -1, "crashes": c.crashes,
                   "kinds": stats.kinds.map { "\($0.label)=\($0.value)" }])
        case "hloff":
            highlighter?.stop()
            write(["ok": true])
        case "presskey":
            let ms = parts.count >= 2 ? (Int(parts[1]) ?? 100) : 100
            let sc = AppSettings.shared.shortcut
            let src = CGEventSource(stateID: .hidSystemState)
            var flags = CGEventFlags()
            if sc.modifiers & UInt32(cmdKey) != 0 { flags.insert(.maskCommand) }
            if sc.modifiers & UInt32(optionKey) != 0 { flags.insert(.maskAlternate) }
            if sc.modifiers & UInt32(controlKey) != 0 { flags.insert(.maskControl) }
            if sc.modifiers & UInt32(shiftKey) != 0 { flags.insert(.maskShift) }
            let down = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(sc.keyCode), keyDown: true)
            let up = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(sc.keyCode), keyDown: false)
            down?.flags = flags
            up?.flags = flags
            down?.post(tap: .cghidEventTap)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
                up?.post(tap: .cghidEventTap)
                write(["ok": true, "pressedMs": ms, "highlightActive": highlighter?.isActive ?? false])
            }
        default:
            write(["error": "unknown command \(cmd)"])
        }
    }

    static func reportHighlight(_ r: TermHighlighter.Report, _ marks: [TermHighlighter.Mark]) {
        write([
            "outcome": r.outcome, "readMs": r.readMs, "firstTermMs": r.firstTermMs, "totalMs": r.totalMs,
            "blocks": r.blocks, "chars": r.chars, "nodes": r.nodes, "cached": r.cached, "fromAI": r.fromAI,
            "unplaced": r.unplaced, "error": r.error ?? NSNull(), "ocrPlaced": r.ocrPlaced, "ocrMs": r.ocrMs,
            "marks": marks.map { m in
                ["term": m.term.text, "kind": m.term.kind, "gloss": m.term.gloss,
                 "rects": m.rects.map { [Int($0.minX), Int($0.minY), Int($0.width), Int($0.height)] }] as [String: Any]
            },
        ])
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
