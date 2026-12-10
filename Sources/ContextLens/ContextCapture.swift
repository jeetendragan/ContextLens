import AppKit
import ApplicationServices

/// Everything we know about what the user is pointing at.
struct CapturedContext {
    var appName = ""
    var windowTitle: String?
    var url: String?
    var selection: String?
    var hoveredWord: String?
    var hoveredSentence: String?
    var elementText: String?
    var pageText: String?
    var cursorPoint: CGPoint = .zero      // global screen coords, top-left origin
    var screenshotJPEG: Data?
    /// Set when the pointer is on a hyperlink: the hotkey opens it in a preview instead of a card.
    var linkURL: URL?
    /// Keyboard focus is in a one-line field away from the pointer (an address or search bar):
    /// its selection, or what ⌘C would copy from it, isn't what the user is pointing at.
    var focusInFieldElsewhere = false
    /// How the hovered word was found (for logs and the debug harness).
    var wordSource = ""
    /// What the target already is, from the underline pass ("Investor · VC firm, led the Series E").
    var entityHint: String?

    var hasAnyText: Bool {
        selection != nil || hoveredWord != nil || elementText != nil || pageText != nil
    }

    var summaryLine: String {
        let target = selection ?? hoveredWord ?? elementText.map { String($0.prefix(40)) }
        if let target { return "\(appName) · “\(target.prefix(40))”" }
        return appName
    }
}

// MARK: - Accessibility helpers

enum AX {
    static func raw(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var out: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &out) == .success else { return nil }
        return out
    }

    static func string(_ el: AXUIElement, _ attr: String) -> String? {
        raw(el, attr) as? String
    }

    static func int(_ el: AXUIElement, _ attr: String) -> Int? {
        (raw(el, attr) as? NSNumber)?.intValue
    }

    static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let v = raw(el, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        (raw(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    static func url(_ el: AXUIElement, _ attr: String) -> String? {
        guard let v = raw(el, attr) else { return nil }
        if let u = v as? URL { return u.absoluteString }
        if let s = v as? String { return s }
        return nil
    }

    static func param(_ el: AXUIElement, _ attr: String, _ param: CFTypeRef) -> CFTypeRef? {
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, attr as CFString, param, &out) == .success else { return nil }
        return out
    }

    static func role(_ el: AXUIElement) -> String? { string(el, kAXRoleAttribute) }

    static func isSecure(_ el: AXUIElement) -> Bool {
        string(el, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
    }

    /// The most useful text an element exposes.
    static func text(of el: AXUIElement) -> String? {
        for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let s = string(el, attr), !s.trimmed.isEmpty { return s }
        }
        return nil
    }
}

// MARK: - Capture

enum ContextCapture {
    private static let lock = NSLock()
    private static var webEnabledPIDs = Set<pid_t>()

    /// Reads selection, the word under the cursor and nearby text. Runs off the main thread.
    static func captureText(at point: CGPoint, frontPID: pid_t?, frontName: String) -> CapturedContext {
        var ctx = captureViaAX(at: point, frontPID: frontPID, frontName: frontName)
        ctx.appName = cleanName(ctx.appName)

        // Many apps (Pages, WhatsApp, Catalyst and Electron apps, PDF viewers) don't report their selection
        // through accessibility. Copy it instead (the user's clipboard is restored). Skipped for code
        // editors, which copy the whole current line when nothing is selected. With no selection, most
        // apps don't touch the clipboard, so this costs only a short wait.
        if ctx.selection == nil, !ctx.focusInFieldElsewhere, AXIsProcessTrusted(), let frontPID,
           !copiesLineWithoutSelection(frontPID),
           let copied = SelectionCopier.copySelection(from: frontPID) {
            ctx.selection = String(copied.prefix(2000))
        }

        // A "word" that isn't in the text around the pointer is a UI label (e.g. "Message"), not the target.
        if let w = ctx.hoveredWord, let around = ctx.hoveredSentence ?? ctx.elementText,
           !around.localizedCaseInsensitiveContains(w) {
            ctx.hoveredWord = nil
        }
        return ctx
    }

    /// Some app names carry invisible direction marks (e.g. WhatsApp's).
    static func cleanName(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        })).trimmed
    }

    private static let lineCopyingEditors = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92", // Cursor
        "com.google.antigravity", "com.exafunction.windsurf", "com.sublimetext", "com.jetbrains.", "dev.zed.Zed",
    ]

    private static func copiesLineWithoutSelection(_ pid: pid_t) -> Bool {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return lineCopyingEditors.contains { id.hasPrefix($0) } || id.lowercased().contains("antigravity")
    }

    private static func captureViaAX(at point: CGPoint, frontPID: pid_t?, frontName: String) -> CapturedContext {
        var ctx = CapturedContext()
        ctx.cursorPoint = point
        ctx.appName = frontName

        guard AXIsProcessTrusted() else { return ctx }

        // Chrome / Electron only build their accessibility tree when asked.
        if let frontPID, enableWebAccessibility(frontPID) {
            usleep(300_000)
        }

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.6)

        // 1. Explicit selection wins. Ask system-wide, then the front app directly (some apps only answer that).
        var focusedCandidates: [AXUIElement] = []
        if let f = AX.element(system, kAXFocusedUIElementAttribute) { focusedCandidates.append(f) }
        if let frontPID {
            let app = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(app, 0.6)
            if let f = AX.element(app, kAXFocusedUIElementAttribute) { focusedCandidates.append(f) }
        }
        for focused in focusedCandidates where !AX.isSecure(focused) {
            if isField(focused), !contains(focused, point) {
                ctx.focusInFieldElsewhere = true
                continue
            }
            var sel = AX.string(focused, kAXSelectedTextAttribute)
            if (sel ?? "").trimmed.isEmpty,
               let range = AX.param(focused, "AXSelectedTextMarkerRange", kCFNull) ?? AX.raw(focused, "AXSelectedTextMarkerRange"),
               let s = AX.param(focused, "AXStringForTextMarkerRange", range) as? String {
                sel = s
            }
            if let s = sel?.trimmed, !s.isEmpty {
                ctx.selection = String(s.prefix(2000))
                break
            }
        }

        // 2. Element under the cursor.
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              var el = hit, !AX.isSecure(el) else { return ctx }
        // Chrome's hit test can stop at a container (it refines asynchronously): walk down to the text.
        if AX.text(of: el) == nil, let deeper = deepest(under: el, at: point) { el = deeper }

        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        if pid != 0, let name = NSRunningApplication(processIdentifier: pid)?.localizedName {
            ctx.appName = name
        }

        ctx.linkURL = linkURL(at: el)
        if ctx.linkURL == nil, ctx.selection == nil { ctx.linkURL = webLink(near: el, at: point, system: system) }
        readHovered(el, point: point, into: &ctx)
        if ctx.hoveredWord == nil, !inWebArea(el) {
            // Apps whose position lookup is unreliable but report bounds per range (Preview's PDFs).
            readHoveredViaBounds(el, point: point, into: &ctx)
        }
        if ctx.hoveredWord == nil || inWebArea(el) {
            // Chrome, Safari and Electron (Slack) expose positions through text markers instead
            // (Chrome's character-range answer points at the element's start, so markers win on web pages).
            let fallback = (ctx.hoveredWord, ctx.hoveredSentence, ctx.wordSource)
            ctx.hoveredWord = nil
            readHoveredViaTextMarkers(el, point: point, into: &ctx)
            if ctx.hoveredWord == nil { readHoveredViaBounds(el, point: point, into: &ctx) }
            if ctx.hoveredWord == nil {
                // Chrome builds per-character layout info only after the first request: ask again shortly.
                usleep(200_000)
                readHoveredViaTextMarkers(el, point: point, into: &ctx)
                if ctx.hoveredWord == nil { readHoveredViaBounds(el, point: point, into: &ctx) }
            }
            // A range at 0 on a web page is Chrome's non-answer: better no word (Claude then picks the
            // key term from the element's text) than the wrong one.
            if ctx.hoveredWord == nil, fallback.2 != "range@0" {
                (ctx.hoveredWord, ctx.hoveredSentence, ctx.wordSource) = fallback
            }
        }
        if ctx.hoveredWord == nil, let e = AX.string(el, kAXValueAttribute)?.trimmed, !e.isEmpty, e.count <= 60 {
            // A short element (a link, a name, a label) is itself the best guess for the target.
            ctx.hoveredWord = e
        }
        readSurroundings(of: el, into: &ctx)
        return ctx
    }

    /// Finds the hovered word by asking for each word's on-screen bounds (Chrome, where position
    /// lookups don't work but per-range bounds do).
    private static func readHoveredViaBounds(_ el: AXUIElement, point: CGPoint, into ctx: inout CapturedContext) {
        guard let text = AX.string(el, kAXValueAttribute), !text.isEmpty, text.count <= 3000 else { return }
        let ns = text as NSString
        var hitRange: NSRange?
        var best = CGFloat.greatestFiniteMagnitude
        var checked = 0
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byWords) { _, r, _, stop in
            checked += 1
            if checked > 400 { stop.pointee = true; return }
            var cf = CFRange(location: r.location, length: r.length)
            guard let rv = AXValueCreate(.cfRange, &cf),
                  let b = AX.param(el, kAXBoundsForRangeParameterizedAttribute, rv),
                  CFGetTypeID(b) == AXValueGetTypeID() else { stop.pointee = true; return }
            var rect = CGRect.zero
            // Word boxes can overlap the next line (PDFs): of the boxes holding the point, take the closest.
            if AXValueGetValue(b as! AXValue, .cgRect, &rect), rect.width > 0,
               rect.insetBy(dx: -2, dy: -2).contains(point) {
                let d = abs(rect.midY - point.y) * 2 + abs(rect.midX - point.x)
                if d < best { best = d; hitRange = r }
            }
        }
        guard let r = hitRange else { return }
        ctx.hoveredWord = ns.substring(with: r)
        ctx.hoveredSentence = TextUtil.sentence(in: text, at: r.location)
        ctx.wordSource = "bounds"
    }

    private static func inWebArea(_ el: AXUIElement) -> Bool {
        var cur: AXUIElement? = el
        for _ in 0..<15 {
            guard let c = cur else { return false }
            if AX.role(c) == "AXWebArea" { return true }
            cur = AX.element(c, kAXParentAttribute)
        }
        return false
    }

    /// The innermost descendant with text whose frame contains the point (a few levels down).
    private static func deepest(under el: AXUIElement, at p: CGPoint) -> AXUIElement? {
        var cur = el
        var found: AXUIElement?
        for _ in 0..<8 {
            let kids = AX.children(cur).prefix(200).filter { frame(of: $0)?.contains(p) ?? false }
            guard let next = kids.first(where: { AX.text(of: $0) != nil }) ?? kids.first else { break }
            if AX.text(of: next) != nil { found = next }
            cur = next
        }
        return found
    }

    private static func frame(of el: AXUIElement) -> CGRect? {
        guard let pv = AX.raw(el, kAXPositionAttribute), let sv = AX.raw(el, kAXSizeAttribute),
              CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
        return CGRect(origin: pos, size: size)
    }

    private static func isField(_ el: AXUIElement) -> Bool {
        let role = AX.role(el) ?? ""
        return role == "AXTextField" || role == "AXComboBox" || role == "AXSearchField"
    }

    private static func contains(_ el: AXUIElement, _ p: CGPoint) -> Bool {
        guard let f = frame(of: el) else { return true }
        return f.insetBy(dx: -4, dy: -4).contains(p)
    }

    /// Returns true if this is the first time we enabled it for this process.
    static func enableWebAccessibility(_ pid: pid_t) -> Bool {
        lock.lock()
        let isNew = webEnabledPIDs.insert(pid).inserted
        lock.unlock()
        guard isNew else { return false }
        let app = AXUIElementCreateApplication(pid)
        let result = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return result == .success
    }

    private static func readHovered(_ el: AXUIElement, point: CGPoint, into ctx: inout CapturedContext) {
        let text = AX.text(of: el)
        if let t = text?.trimmed, !t.isEmpty {
            ctx.elementText = String(t.prefix(1500))
        }

        // Exact character under the cursor, where the app supports it.
        var p = point
        guard let axPoint = AXValueCreate(.cgPoint, &p),
              let rangeRef = AX.param(el, kAXRangeForPositionParameterizedAttribute, axPoint),
              CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return }

        var r = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &r), r.location >= 0 else { return }
        // Chrome answers this with the element's start, wherever the pointer is. Check the character's
        // bounds when the app can give them, and let the text-marker path try instead if they're elsewhere.
        var one = CFRange(location: r.location, length: 1)
        if let rv = AXValueCreate(.cfRange, &one),
           let b = AX.param(el, kAXBoundsForRangeParameterizedAttribute, rv), CFGetTypeID(b) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(b as! AXValue, .cgRect, &rect), rect.width > 0,
               !rect.insetBy(dx: -8, dy: -6).contains(point) {
                return
            }
        }

        var source = text
        var offset = 0
        if source == nil || (source! as NSString).length <= r.location {
            let total = AX.int(el, kAXNumberOfCharactersAttribute) ?? (r.location + 300)
            let start = max(0, r.location - 300)
            let length = max(0, min(600, total - start))
            var wanted = CFRange(location: start, length: length)
            if length > 0, let rv = AXValueCreate(.cfRange, &wanted),
               let s = AX.param(el, kAXStringForRangeParameterizedAttribute, rv) as? String {
                source = s
                offset = start
            }
        }
        guard let s = source else { return }
        let idx = r.location - offset
        ctx.hoveredWord = TextUtil.word(in: s, at: idx)
        ctx.wordSource = "range@\(r.location)"
        ctx.hoveredSentence = TextUtil.sentence(in: s, at: idx)
    }

    /// Link, word and element text at a point, without selection handling or fallbacks.
    /// Used for our own cards (call off the main thread: AX calls into our own process are served there).
    static func pointInfo(at point: CGPoint) -> CapturedContext {
        var ctx = CapturedContext()
        guard AXIsProcessTrusted() else { return ctx }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.6)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let el = hit else { return ctx }
        ctx.linkURL = linkURL(at: el)
        readHovered(el, point: point, into: &ctx)
        return ctx
    }

    /// The link at a point on a web page whose hit test didn't lead to one. Chrome answers the first hit test
    /// with whatever it last knew and works out the real one in the background, so ask again, then look through
    /// the page for a link around the point.
    private static func webLink(near el: AXUIElement, at point: CGPoint, system: AXUIElement) -> URL? {
        guard AX.role(el) == "AXWebArea" || inWebArea(el) else { return nil }
        for _ in 0..<2 {
            usleep(60_000)
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
               let h = hit, let u = linkURL(at: h) { return u }
        }
        let deadline = Date().addingTimeInterval(0.3)
        var stack = [el], visited = 0
        while let e = stack.popLast(), visited < 800, Date() < deadline {
            visited += 1
            if AX.role(e) == "AXLink", let u = linkURL(at: e) { return u }
            // Last child first: later siblings draw on top.
            stack += AX.children(e).filter { frame(of: $0)?.contains(point) == true }
        }
        return nil
    }

    /// The http(s) URL of the link the element belongs to, if any.
    private static func linkURL(at el: AXUIElement) -> URL? {
        var cur: AXUIElement? = el
        for _ in 0..<6 {
            guard let c = cur else { return nil }
            let role = AX.role(c)
            if role == "AXWebArea" { return nil }
            if role == "AXLink", let s = AX.url(c, "AXURL"), let u = URL(string: s),
               let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return u
            }
            cur = AX.element(c, kAXParentAttribute)
        }
        return nil
    }

    /// WebKit/Chromium text-marker API: word and sentence at a screen point.
    private static func readHoveredViaTextMarkers(_ el: AXUIElement, point: CGPoint, into ctx: inout CapturedContext) {
        var p = point
        guard let axPoint = AXValueCreate(.cgPoint, &p) else { return }

        // Ask the hovered element first, then its ancestors up to the web area.
        var candidates: [AXUIElement] = []
        var cur: AXUIElement? = el
        for _ in 0..<12 {
            guard let c = cur else { break }
            candidates.append(c)
            if AX.role(c) == "AXWebArea" { break }
            cur = AX.element(c, kAXParentAttribute)
        }

        // The web area answers for the whole page; Chrome's per-element answers can point at the element's start.
        if let area = candidates.last, AX.role(area) == "AXWebArea" {
            candidates.removeLast()
            candidates.insert(area, at: 0)
        }
        for host in candidates {
            guard let marker = AX.param(host, "AXTextMarkerForPosition", axPoint) else { continue }

            func string(_ rangeAttr: String) -> String? {
                guard let range = AX.param(host, rangeAttr, marker),
                      let s = AX.param(host, "AXStringForTextMarkerRange", range) as? String else { return nil }
                let t = s.trimmed
                return t.isEmpty ? nil : t
            }

            let isWord: (String) -> Bool = { $0.count <= 80 && $0.rangeOfCharacter(from: .alphanumerics) != nil }
            let word = [string("AXRightWordTextMarkerRangeForTextMarker"),
                        string("AXLeftWordTextMarkerRangeForTextMarker")]
                .compactMap { $0 }.first(where: isWord)
            guard let word else { continue }
            ctx.hoveredWord = word
            ctx.wordSource = "marker:" + (AX.role(host) ?? "?")

            if let sentence = string("AXSentenceTextMarkerRangeForTextMarker"), sentence.count <= 500 {
                ctx.hoveredSentence = sentence
            } else if let para = string("AXParagraphTextMarkerRangeForTextMarker") {
                let ns = para as NSString
                let r = ns.range(of: word)
                ctx.hoveredSentence = r.location == NSNotFound
                    ? String(para.prefix(500))
                    : TextUtil.sentence(in: para, at: r.location)
            }
            return
        }
    }

    /// Window title, URL, and text from the nearest ancestors of the hovered element.
    private static func readSurroundings(of el: AXUIElement, into ctx: inout CapturedContext) {
        var webArea: AXUIElement?
        var window: AXUIElement? = AX.element(el, kAXWindowAttribute)
        var chain: [AXUIElement] = []

        var cur: AXUIElement? = el
        var depth = 0
        while let c = cur, depth < 40 {
            let role = AX.role(c)
            if role == "AXWebArea", webArea == nil { webArea = c }
            if role == kAXWindowRole { if window == nil { window = c }; break }
            if !CFEqual(c, el) { chain.append(c) }
            cur = AX.element(c, kAXParentAttribute)
            depth += 1
        }

        if let window { ctx.windowTitle = AX.string(window, kAXTitleAttribute) }
        if let webArea { ctx.url = AX.url(webArea, "AXURL") }
        if ctx.url == nil, let window, let doc = AX.string(window, "AXDocument"), doc.hasPrefix("http") {
            ctx.url = doc
        }

        // Walk up until an ancestor holds a useful amount of text.
        let deadline = Date().addingTimeInterval(0.6)
        var best = ""
        for ancestor in chain.prefix(10) {
            if Date() > deadline { break }
            let collected = TextCollector.collect(from: ancestor, maxNodes: 700, deadline: deadline)
            if collected.count > best.count { best = collected }
            if best.count >= 1800 || AX.role(ancestor) == "AXWebArea" { break }
        }
        let trimmed = best.trimmed
        if !trimmed.isEmpty { ctx.pageText = String(trimmed.prefix(4000)) }
    }
}

/// Runs a copy action, returns what it put on the clipboard, then restores the user's clipboard.
enum Clipboard {
    static func capture(waitUpTo ms: Int = 0, _ copyAction: () -> Void) -> String? {
        let pb = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types { if let data = item.data(forType: t) { d[t] = data } }
            return d
        }
        let before = pb.changeCount
        copyAction()

        var waited = 0
        while pb.changeCount == before && waited < ms {
            usleep(30_000)
            waited += 30
        }
        guard pb.changeCount != before else { return nil }
        if ms > 0 { usleep(20_000) }
        let copied = pb.string(forType: .string)

        pb.clearContents()
        if !saved.isEmpty {
            pb.writeObjects(saved.map { d -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (t, data) in d { item.setData(data, forType: t) }
                return item
            })
        }
        let t = copied?.trimmed ?? ""
        return t.isEmpty ? nil : t
    }
}

/// Copies another app's selection with a synthetic ⌘C.
enum SelectionCopier {
    static func copySelection(from pid: pid_t) -> String? {
        Clipboard.capture(waitUpTo: 250) {
            let src = CGEventSource(stateID: .combinedSessionState)
            let c = CGKeyCode(8) // kVK_ANSI_C
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: false) else { return }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(pid)
            up.postToPid(pid)
        }
    }
}

enum TextCollector {
    private static let textRoles: Set<String> = [
        "AXStaticText", "AXTextArea", "AXTextField", "AXHeading", "AXCell", "AXLink", "AXButton"
    ]

    static func collect(from root: AXUIElement, maxNodes: Int, deadline: Date) -> String {
        var pieces: [String] = []
        var stack: [AXUIElement] = [root]
        var visited = 0
        var chars = 0

        while let node = stack.popLast(), visited < maxNodes, chars < 12_000, Date() < deadline {
            visited += 1
            let role = AX.role(node) ?? ""
            if role == "AXStaticText" || role == "AXTextArea" || role == "AXTextField" {
                if !AX.isSecure(node), let v = AX.string(node, kAXValueAttribute)?.trimmed, !v.isEmpty {
                    if pieces.last != v { pieces.append(v); chars += v.count }
                }
                if role == "AXStaticText" { continue }
            } else if !textRoles.contains(role), let title = AX.string(node, kAXTitleAttribute)?.trimmed,
                      !title.isEmpty, title.count < 200 {
                pieces.append(title); chars += title.count
            }
            // Catalyst/Electron apps (WhatsApp, Slack…) often put message text in the description.
            if role != "AXStaticText", let d = AX.string(node, kAXDescriptionAttribute)?.trimmed,
               d.count > 2, d.count < 1500, pieces.last != d, !pieces.suffix(3).contains(d) {
                pieces.append(d); chars += d.count
            }
            stack.append(contentsOf: AX.children(node).reversed())
        }
        return pieces.joined(separator: "\n")
    }
}

enum TextUtil {
    static func word(in s: String, at index: Int) -> String? {
        // The pointer often sits on a space or punctuation next to the word; look at neighbours too.
        for i in [index, index - 1, index + 1, index - 2, index + 2] {
            if let w = substring(in: s, at: i, options: .byWords, maxLength: 80, exact: true) { return w }
        }
        return nil
    }

    static func sentence(in s: String, at index: Int) -> String? {
        if let sentence = substring(in: s, at: index, options: .bySentences, maxLength: 500) {
            return sentence
        }
        // Very long "sentence": take a window around the index.
        let ns = s as NSString
        let start = max(0, index - 200)
        let len = min(400, ns.length - start)
        guard len > 0 else { return nil }
        return ns.substring(with: NSRange(location: start, length: len)).trimmed
    }

    private static func substring(in s: String, at index: Int, options: NSString.EnumerationOptions,
                                  maxLength: Int, exact: Bool = false) -> String? {
        let ns = s as NSString
        guard ns.length > 0 else { return nil }
        if exact && (index < 0 || index >= ns.length) { return nil }
        let idx = min(max(0, index), ns.length - 1)
        var found: String?
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: options) { sub, range, _, stop in
            if NSLocationInRange(idx, range) {
                found = sub
                stop.pointee = true
            } else if range.location > idx {
                stop.pointee = true
            }
        }
        guard let f = found?.trimmed, !f.isEmpty, f.count <= maxLength else { return nil }
        return f
    }
}

extension StringProtocol {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Recognises URL-shaped text (plain-text links in PDFs, chats, code) so the hotkey can open it.
enum URLSniffer {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let bareTLDs: Set<String> = ["com", "org", "net", "io", "ai", "dev", "edu", "gov", "co", "app", "me", "xyz", "info", "us", "uk", "in", "de"]

    /// A URL for what the user is pointing at, if it is one.
    static func url(for c: CapturedContext) -> URL? {
        if let sel = c.selection { return url(inWhole: sel) }
        // No selection: the URL token that contains the hovered word.
        // The whole token first: the "word" may be just part of it (e.g. the host of a longer URL).
        guard let word = c.hoveredWord else { return nil }
        for text in [c.hoveredSentence, c.elementText].compactMap({ $0 }) {
            for (u, token) in links(in: text) where token.contains(word) { return u }
        }
        return url(inWhole: word)
    }

    /// The text as a whole is a URL (allowing surrounding punctuation and line-wrapped URLs).
    static func url(inWhole raw: String) -> URL? {
        var t = raw.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "<>()[]{}\"'“”‘’.,;:!"))
        guard !t.isEmpty, t.count <= 2000 else { return nil }
        // A URL wrapped across lines in a PDF: join the pieces.
        if t.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            let joined = t.components(separatedBy: .whitespacesAndNewlines).joined()
            guard joined.lowercased().hasPrefix("http"), !t.contains(" ") || t.components(separatedBy: " ").count <= 2
            else { return nil }
            t = joined
        }
        let lower = t.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            // Bare domains: require www., a path, or a common TLD, so "Node.js" doesn't count.
            let host = String(lower.split(separator: "/").first ?? "")
            let tld = host.split(separator: ".").last.map(String.init) ?? ""
            guard host.contains("."), lower.hasPrefix("www.") || lower.contains("/") || bareTLDs.contains(tld)
            else { return nil }
        }
        let ns = t as NSString
        guard let m = detector?.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
              m.range.location == 0, m.range.length == ns.length, let u = m.url,
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        // Bare domains get https, not the detector's default http.
        if !lower.hasPrefix("http"), let secure = URL(string: "https://" + t) { return secure }
        return u
    }

    private static func links(in text: String) -> [(URL, String)] {
        let ns = text as NSString
        return (detector?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? []).compactMap { m in
            guard let u = m.url, let s = u.scheme?.lowercased(), s == "http" || s == "https" else { return nil }
            let token = ns.substring(with: m.range)
            // Bare domains get https, not the detector's default http.
            if !token.lowercased().hasPrefix("http"), let secure = URL(string: "https://" + token) { return (secure, token) }
            return (u, token)
        }
    }
}
