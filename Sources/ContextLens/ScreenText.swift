import AppKit
import ApplicationServices

/// A run of visible text on screen, from one accessibility element.
struct ScreenTextBlock: @unchecked Sendable {
    let element: AXUIElement
    let text: String
    /// UTF-16 offset of `text` within the element's value (non-zero for a scrolled text area).
    let offset: Int
    let frame: CGRect
    /// A button or link whose text has no per-character positions (Google's inline entity chips):
    /// it is located by its frame.
    var atomic = false
}

/// The visible text of the front window, with the elements it came from (for on-screen positions).
struct ScreenText: @unchecked Sendable {
    var pid: pid_t = 0
    var appName = ""
    var bundleID = ""
    var windowTitle: String?
    var url: String?
    var webArea: AXUIElement?
    /// The part of the screen that shows the content (top-left coordinates).
    var clip: CGRect = .zero
    var blocks: [ScreenTextBlock] = []
    var nodes = 0
    var joined: String { blocks.map(\.text).joined(separator: "\n") }
    /// Identifies the page or document, for the term cache.
    var pageKey: String { bundleID + "|" + (url ?? windowTitle ?? "") }
}

enum AXGeom {
    static func frame(of el: AXUIElement) -> CGRect? {
        guard let pv = AX.raw(el, kAXPositionAttribute), let sv = AX.raw(el, kAXSizeAttribute),
              CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
        return CGRect(origin: pos, size: size)
    }

    static func rect(_ v: CFTypeRef?) -> CGRect? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &r) else { return nil }
        return r
    }
}

/// Reads the visible text of an app's front window through accessibility. Runs off the main thread.
enum ScreenTextReader {
    static let maxChars = 9000

    static func read(pid: pid_t, deadline seconds: TimeInterval = 1.5) -> ScreenText? {
        guard AXIsProcessTrusted() else { return nil }
        // Chrome / Electron only build their accessibility tree when asked.
        if ContextCapture.enableWebAccessibility(pid) { usleep(300_000) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let win = AX.element(app, kAXFocusedWindowAttribute) ?? AX.element(app, kAXMainWindowAttribute),
              let winFrame = AXGeom.frame(of: win) else { return nil }

        var st = ScreenText()
        st.pid = pid
        let running = NSRunningApplication(processIdentifier: pid)
        st.appName = ContextCapture.cleanName(running?.localizedName ?? "")
        st.bundleID = running?.bundleIdentifier ?? ""
        st.windowTitle = AX.string(win, kAXTitleAttribute)
        st.clip = winFrame

        var root = win
        if let area = findWebArea(in: win) {
            // Browsers: only the page, not tabs, toolbars or the address bar.
            root = area
            st.webArea = area
            st.url = AX.url(area, "AXURL")
            var clip = winFrame
            if let f = AXGeom.frame(of: area), f.width > 0, f.height > 0 { clip = clip.intersection(f) }
            if let parent = AX.element(area, kAXParentAttribute), AX.role(parent) == "AXScrollArea",
               let f = AXGeom.frame(of: parent), f.width > 0, f.height > 0 {
                clip = clip.intersection(f)
            }
            st.clip = clip
        }
        if st.url == nil, let doc = AX.string(win, "AXDocument"), doc.hasPrefix("http") { st.url = doc }

        collect(from: root, into: &st, deadline: Date().addingTimeInterval(seconds))
        return st
    }

    private static func findWebArea(in win: AXUIElement) -> AXUIElement? {
        var queue: [AXUIElement] = [win]
        var visited = 0
        while !queue.isEmpty, visited < 800 {
            let el = queue.removeFirst()
            visited += 1
            if AX.role(el) == "AXWebArea" { return el }
            queue.append(contentsOf: AX.children(el))
        }
        return nil
    }

    private static let skipRoles: Set<String> = [
        "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem", "AXButton", "AXPopUpButton", "AXMenuButton",
        "AXTextField", "AXSearchField", "AXComboBox", "AXScrollBar", "AXImage",
    ]

    /// Chrome and Safari read these out around search highlights; they aren't on screen.
    private static let hiddenMarkers: Set<String> = ["[Highlight start]", "[Highlight end]"]

    /// A button or link with a short title and no children, sitting inline right after text on the same line.
    private static func inlineChip(_ el: AXUIElement, frame f: CGRect, after prev: ScreenTextBlock?) -> ScreenTextBlock? {
        guard let prev, f.height > 0, f.height <= 32, f.width > 0,
              abs(prev.frame.maxY - f.maxY) < 6, f.minX - prev.frame.maxX < 24, f.minX - prev.frame.maxX > -24,
              AX.children(el).isEmpty,
              let title = AX.string(el, kAXTitleAttribute)?.trimmed, title.count >= 2, title.count <= 60
        else { return nil }
        return ScreenTextBlock(element: el, text: title, offset: 0, frame: f, atomic: true)
    }

    /// Depth-first in reading order; skips subtrees that are off screen.
    private static func collect(from root: AXUIElement, into st: inout ScreenText, deadline: Date) {
        var stack: [AXUIElement] = [root]
        var chars = 0
        let attrs = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute] as CFArray

        while let el = stack.popLast(), st.nodes < 6000, chars < maxChars, Date() < deadline {
            st.nodes += 1
            var out: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &out) == .success,
                  let values = out as? [AnyObject], values.count == 4 else { continue }
            let role = values[0] as? String ?? ""
            var frame: CGRect?
            if CFGetTypeID(values[1]) == AXValueGetTypeID(), CFGetTypeID(values[2]) == AXValueGetTypeID() {
                var pos = CGPoint.zero, size = CGSize.zero
                if AXValueGetValue(values[1] as! AXValue, .cgPoint, &pos), AXValueGetValue(values[2] as! AXValue, .cgSize, &size) {
                    frame = CGRect(origin: pos, size: size)
                }
            }
            if let f = frame, f.width > 0, f.height > 0, !f.intersects(st.clip) { continue }
            if role == "AXButton" || role == "AXLink", let f = frame, let b = inlineChip(el, frame: f, after: st.blocks.last) {
                // Google shows linked names ("Jeff Bezos") as buttons inside a sentence, with no text inside.
                st.blocks.append(b)
                chars += b.text.count
                continue
            }
            if skipRoles.contains(role) { continue }

            switch role {
            case "AXStaticText":
                guard let f = frame, f.width > 0, f.height > 0,
                      let v = AX.string(el, kAXValueAttribute), !v.trimmed.isEmpty,
                      !hiddenMarkers.contains(v.trimmed) else { continue }
                if st.blocks.last?.text == v { continue }
                st.blocks.append(ScreenTextBlock(element: el, text: v, offset: 0, frame: f))
                chars += v.count
                continue
            case "AXTextArea":
                guard !AX.isSecure(el), let f = frame, let v = AX.string(el, kAXValueAttribute), !v.isEmpty else { continue }
                let ns = v as NSString
                var range = NSRange(location: 0, length: min(ns.length, maxChars))
                if let rv = AX.raw(el, kAXVisibleCharacterRangeAttribute), CFGetTypeID(rv) == AXValueGetTypeID() {
                    var cf = CFRange()
                    if AXValueGetValue(rv as! AXValue, .cfRange, &cf), cf.location >= 0, cf.location < ns.length {
                        range = NSRange(location: cf.location, length: min(cf.length, ns.length - cf.location, maxChars))
                    }
                }
                let visible = ns.substring(with: range)
                guard !visible.trimmed.isEmpty else { continue }
                st.blocks.append(ScreenTextBlock(element: el, text: visible, offset: range.location, frame: f))
                chars += visible.count
                continue
            default:
                break
            }
            if let kids = values[3] as? [AXUIElement] {
                stack.append(contentsOf: kids.reversed())
            }
        }
    }
}

/// Finds where a term sits on screen.
enum TermLocator {
    struct Hit {
        let block: Int
        let range: NSRange     // within the block's text
        let rects: [CGRect]    // one per line, top-left coordinates
    }

    /// The first visible, whole-word occurrence of `term` (exact case first, then any case).
    static func locate(_ term: String, in st: ScreenText, avoiding taken: [CGRect] = []) -> Hit? {
        for options in [NSString.CompareOptions(), .caseInsensitive] {
            for (i, b) in st.blocks.enumerated() {
                let ns = b.text as NSString
                var search = NSRange(location: 0, length: ns.length)
                while search.length > 0 {
                    let r = ns.range(of: term, options: options, range: search)
                    if r.location == NSNotFound { break }
                    if isWholeWord(r, in: ns),
                       let rects = rects(for: r, text: ns.substring(with: r), block: b, in: st),
                       !rects.contains(where: { rect in taken.contains { $0.intersects(rect) } }) {
                        return Hit(block: i, range: r, rects: rects)
                    }
                    let next = r.location + max(r.length, 1)
                    search = NSRange(location: next, length: max(0, ns.length - next))
                }
            }
        }
        return nil
    }

    /// Fresh positions for an occurrence found earlier (after scrolling).
    static func rects(for range: NSRange, in block: ScreenTextBlock, st: ScreenText) -> [CGRect]? {
        rects(for: range, text: (block.text as NSString).substring(with: range), block: block, in: st)
    }

    private static func isWholeWord(_ r: NSRange, in ns: NSString) -> Bool {
        let letters = CharacterSet.alphanumerics
        func isLetter(_ i: Int) -> Bool {
            guard i >= 0, i < ns.length, let u = UnicodeScalar(ns.character(at: i)) else { return false }
            return letters.contains(u)
        }
        return !isLetter(r.location - 1) && !isLetter(r.location + r.length)
    }

    private static func rects(for r: NSRange, text: String, block: ScreenTextBlock, in st: ScreenText) -> [CGRect]? {
        if block.atomic {
            // No character positions: the whole chip, or the matching share of it.
            let len = max((block.text as NSString).length, 1)
            let f = block.frame
            let rect = r.length >= len ? f : CGRect(x: f.minX + f.width * CGFloat(r.location) / CGFloat(len), y: f.minY,
                                                   width: f.width * CGFloat(r.length) / CGFloat(len), height: f.height)
            return st.clip.contains(CGPoint(x: rect.midX, y: rect.midY)) ? [rect] : nil
        }
        // One box per word, merged per line: a term can wrap onto the next line.
        var wordRanges: [NSRange] = []
        (text as NSString).enumerateSubstrings(in: NSRange(location: 0, length: (text as NSString).length),
                                               options: .byWords) { _, wr, _, _ in
            wordRanges.append(NSRange(location: r.location + wr.location, length: wr.length))
        }
        if wordRanges.count <= 1 { wordRanges = [r] }
        guard wordRanges.count <= 8 else { return nil }

        var lines: [CGRect] = []
        for wr in wordRanges {
            guard let box = bounds(of: NSRange(location: block.offset + wr.location, length: wr.length), block: block, st: st)
            else { return nil }
            if let i = lines.firstIndex(where: { abs($0.midY - box.midY) < max(4, box.height / 2) }) {
                lines[i] = lines[i].union(box)
            } else {
                lines.append(box)
            }
        }
        // Visible only: the middle of every line must be inside the content area.
        guard !lines.isEmpty, lines.allSatisfy({ st.clip.contains(CGPoint(x: $0.midX, y: $0.midY)) }) else { return nil }
        return lines
    }

    private static func bounds(of range: NSRange, block: ScreenTextBlock, st: ScreenText) -> CGRect? {
        let near = block.frame.insetBy(dx: -6, dy: -6)
        func valid(_ r: CGRect?) -> CGRect? {
            guard let r, r.width > 0, r.height > 0, r.height < 160, near.intersects(r) else { return nil }
            return r
        }
        var cf = CFRange(location: range.location, length: range.length)
        if let rv = AXValueCreate(.cfRange, &cf),
           let r = valid(AXGeom.rect(AX.param(block.element, kAXBoundsForRangeParameterizedAttribute, rv))) {
            return r
        }
        // Web pages: go through text markers on the page.
        if let area = st.webArea, let r = valid(markerBounds(of: range, in: block.element, area: area)) {
            return r
        }
        return nil
    }

    /// Chrome: no per-character bounds and no marker indexes, but markers can be walked one
    /// character at a time from the start of the element. The range's text is checked against `expected`.
    static func walkedMarkerBounds(of range: NSRange, in el: AXUIElement, frame: CGRect, expected: String) -> (CGRect?, String?) {
        var f = frame
        guard range.location + range.length <= 2000,
              let fv = AXValueCreate(.cgRect, &f),
              var m = AX.param(el, "AXStartTextMarkerForBounds", fv) else { return (nil, "no start") }
        func next(_ x: CFTypeRef) -> CFTypeRef? { AX.param(el, "AXNextTextMarkerForTextMarker", x) }
        for _ in 0..<range.location { guard let n = next(m) else { return (nil, "walk") }; m = n }
        var end = m
        for _ in 0..<range.length { guard let n = next(end) else { return (nil, "walk end") }; end = n }
        guard let tr = AX.param(el, "AXTextMarkerRangeForUnorderedTextMarkers", [m, end] as CFArray) else { return (nil, "range") }
        let got = AX.param(el, "AXStringForTextMarkerRange", tr) as? String
        guard got == expected else { return (nil, got) }
        return (AXGeom.rect(AX.param(el, "AXBoundsForTextMarkerRange", tr)), got)
    }

    static func markerBounds(of range: NSRange, in el: AXUIElement, area: AXUIElement) -> CGRect? {
        guard let elRange = AX.param(el, "AXTextMarkerRangeForUIElement", el),
              let start = AX.param(area, "AXStartTextMarkerForTextMarkerRange", elRange),
              let base = (AX.param(area, "AXIndexForTextMarker", start) as? NSNumber)?.intValue,
              let m1 = AX.param(area, "AXTextMarkerForIndex", NSNumber(value: base + range.location)),
              let m2 = AX.param(area, "AXTextMarkerForIndex", NSNumber(value: base + range.location + range.length)),
              let tr = AX.param(area, "AXTextMarkerRangeForUnorderedTextMarkers", [m1, m2] as CFArray)
        else { return nil }
        return AXGeom.rect(AX.param(area, "AXBoundsForTextMarkerRange", tr))
    }
}
