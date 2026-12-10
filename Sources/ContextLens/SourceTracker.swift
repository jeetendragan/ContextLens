import AppKit
import ApplicationServices

/// Where a lookup started: the app, its window, and the tab inside that window (browser tab,
/// Finder/Terminal/TextEdit tab, …). Cards show only while that exact place is in front.
///
/// Read with Accessibility only (no AppleScript, so no Automation prompts):
/// - window: the app's focused window (compared by element identity);
/// - tab: the selected button of the window's tab strip (an AXTabGroup / tab buttons, outside web content);
/// - otherwise the window's document (AXDocument), else its title, stands in for "what's showing".
struct SourceKey: @unchecked Sendable, CustomStringConvertible {
    let pid: pid_t
    var window: AXUIElement?
    var tab: AXUIElement?
    var tabTitle: String?
    var tabIndex: Int?
    var document: String?
    var title: String?

    init(pid: pid_t) { self.pid = pid }

    /// Same place? Anything we couldn't read on either side counts as "don't know", which matches,
    /// so a flaky accessibility read never hides a card by mistake.
    func matches(_ other: SourceKey) -> Bool {
        guard pid == other.pid else { return false }
        if let a = window, let b = other.window, !CFEqual(a, b) { return false }
        // A tab on one side only (Safari's strip appears with the second tab) is settled by the window's title, below.
        if let a = tab, let b = other.tab {
            if CFEqual(a, b) { return true }
            // Some apps rebuild their tab buttons; then the same title at the same place is the same tab.
            guard let t1 = tabTitle, let t2 = other.tabTitle else { return false }
            return tabIndex == other.tabIndex && Self.normalize(t1) == Self.normalize(t2)
        }
        if let a = document, let b = other.document { return a == b }
        if let a = title, let b = other.title { return Self.normalize(a) == Self.normalize(b) }
        return true
    }

    /// Titles that only differ by counters ("Inbox (3)", "• Slack") are the same place.
    static func normalize(_ s: String) -> String {
        s.unicodeScalars.filter { !CharacterSet.decimalDigits.contains($0) && !"()[]•·*".unicodeScalars.contains($0) }
            .map(String.init).joined()
            .trimmingCharacters(in: .whitespaces)
    }

    /// For logs: what was found, without titles or URLs.
    var brief: String {
        "pid=\(pid) window=\(window != nil) tab=\(tab != nil ? "#\(tabIndex ?? -1)" : "-") doc=\(document != nil) title=\(title != nil)"
    }

    var description: String {
        "pid=\(pid) window=\(window != nil) tab=\(tabTitle.map { "“\($0.prefix(40))”#\(tabIndex ?? -1)" } ?? (tab != nil ? "?" : "-")) " +
        "doc=\(document.map { String($0.suffix(40)) } ?? "-") title=\(title.map { String($0.prefix(40)) } ?? "-")"
    }
}

enum SourceTracker {
    private static let roleTabGroup = "AXTabGroup"
    private static let roleRadio = kAXRadioButtonRole as String
    private static let roleWebArea = "AXWebArea"

    /// The place that is in front in `pid` right now. Call off the main thread.
    static func current(pid: pid_t) -> SourceKey {
        var key = SourceKey(pid: pid)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let window = AX.element(app, kAXFocusedWindowAttribute) ?? AX.element(app, kAXMainWindowAttribute)
        else { return key }
        AXUIElementSetMessagingTimeout(window, 0.3)
        key.window = window
        key.title = AX.string(window, kAXTitleAttribute)
        key.document = AX.url(window, kAXDocumentAttribute)
        if let (tab, index, title) = selectedTab(in: window) {
            key.tab = tab
            key.tabIndex = index
            key.tabTitle = title
        }
        return key
    }

    /// The selected tab of the window's tab strip, its position, and its title.
    static func selectedTab(in window: AXUIElement) -> (AXUIElement, Int, String?)? {
        guard let strip = tabStrip(in: window) else { return nil }
        let tabs = tabButtons(of: strip)
        for (i, tab) in tabs.enumerated() where isSelected(tab) {
            return (tab, i, tabTitle(tab))
        }
        return nil
    }

    static func tabTitle(_ tab: AXUIElement) -> String? {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let s = AX.string(tab, attr as String), !s.isEmpty { return s }
        }
        return nil
    }

    static func tabButtons(of strip: AXUIElement) -> [AXUIElement] {
        let kids = AX.children(strip)
        let direct = kids.filter(isTabButton)
        if !direct.isEmpty { return direct }
        // Some strips wrap their buttons one level deeper (e.g. inside a scroll area or group).
        return kids.flatMap { AX.children($0).filter(isTabButton) }
    }

    private static func isTabButton(_ el: AXUIElement) -> Bool {
        let role = AX.role(el)
        let sub = AX.string(el, kAXSubroleAttribute)
        return role == roleRadio || role == "AXTab" || sub == "AXTabButton"
    }

    private static func isSelected(_ el: AXUIElement) -> Bool {
        if let v = AX.raw(el, kAXValueAttribute) as? NSNumber, v.boolValue { return true }
        if let v = AX.raw(el, kAXSelectedAttribute) as? NSNumber, v.boolValue { return true }
        return false
    }

    /// Cached strip per window, so the per-tick cost is a couple of attribute reads.
    nonisolated(unsafe) private static var strips: [(window: AXUIElement, strip: AXUIElement?)] = []
    private static let lock = NSLock()

    static func tabStrip(in window: AXUIElement) -> AXUIElement? {
        lock.lock()
        let cached = strips.first { CFEqual($0.window, window) }
        lock.unlock()
        if let cached {
            // Still alive and still a tab strip? (Tabs come and go; the strip appears with the 2nd tab.)
            if let s = cached.strip, AX.role(s) != nil, !tabButtons(of: s).isEmpty { return s }
            if cached.strip == nil, Date() < nextRescan { return nil }
        }
        let found = findStrip(in: window)
        lock.lock()
        strips.removeAll { CFEqual($0.window, window) }
        strips.append((window, found))
        if strips.count > 24 { strips.removeFirst() }
        lock.unlock()
        if found == nil { nextRescan = Date().addingTimeInterval(2) }
        return found
    }
    nonisolated(unsafe) private static var nextRescan = Date.distantPast

    /// Breadth-first, shallowest first, never inside web content (pages have their own ARIA tabs).
    private static func findStrip(in window: AXUIElement) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        let deadline = Date().addingTimeInterval(0.25)
        while !queue.isEmpty, visited < 600, Date() < deadline {
            let (el, depth) = queue.removeFirst()
            visited += 1
            let role = AX.role(el)
            if role == roleWebArea { continue }
            if depth > 0 {
                let buttons = tabButtons(of: el)
                if role == roleTabGroup, !buttons.isEmpty { return el }
                if buttons.count >= 1, buttons.contains(where: { AX.string($0, kAXSubroleAttribute) == "AXTabButton" }) {
                    return el
                }
            }
            if depth < 8 {
                for child in AX.children(el) { queue.append((child, depth + 1)) }
            }
        }
        return nil
    }
}
