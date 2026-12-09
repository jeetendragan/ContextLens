// A bare window with a web page in it, plus a drawn pointer and key caps, for recording demos of Context Lens
// without touching the real pointer or anyone's browser. Driven by distributed notifications:
//   pointer <x> <y> <ms>   glide the drawn pointer there (top-left screen coordinates)
//   hidepointer            hide it
//   keys <text> | keysoff  show / hide the key cap
import AppKit
import WebKit

final class Stage: NSObject, NSApplicationDelegate {
    let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    let web = WKWebView()
    let pointer = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 30, height: 40), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let caps = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    var at = CGPoint(x: 700, y: 600)
    var timer: Timer?
    var H: CGFloat { NSScreen.screens[0].frame.maxY }

    func applicationDidFinishLaunching(_ n: Notification) {
        let a = CommandLine.arguments           // <html> <x> <y> <w> <h>
        let v = a.dropFirst(2).compactMap(Double.init)
        window.setFrame(NSRect(x: v[0], y: H - v[1] - v[3], width: v[2], height: v[3]), display: true)
        window.title = "The machine behind every chip"
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = web
        web.loadFileURL(URL(fileURLWithPath: a[1]), allowingReadAccessTo: URL(fileURLWithPath: a[1]).deletingLastPathComponent())
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        for p in [pointer, caps] {
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
            p.ignoresMouseEvents = true; p.level = .screenSaver; p.hidesOnDeactivate = false
            p.setAccessibilityElement(false)
        }
        let img = NSImageView(image: NSCursor.arrow.image)
        img.imageScaling = .scaleProportionallyUpOrDown
        img.setAccessibilityElement(false)
        pointer.contentView = img
        DistributedNotificationCenter.default().addObserver(forName: .init("com.jeet.LensStage"), object: nil, queue: .main) { [weak self] n in
            self?.handle((n.object as? String ?? "").split(separator: " ", maxSplits: 1).map(String.init))
        }
    }
    func put(_ p: CGPoint) { at = p; pointer.setFrameOrigin(NSPoint(x: p.x + 2, y: H - p.y - 40 - 2)) }

    func handle(_ c: [String]) {
        let n = (c.count > 1 ? c[1] : "").split(separator: " ").compactMap { Double($0) }
        switch c.first {
        case "pointer" where n.count == 3:
            pointer.orderFrontRegardless()
            let from = at, to = CGPoint(x: n[0], y: n[1]), t0 = Date(), dur = max(n[2], 1) / 1000
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] t in
                let f = min(1, Date().timeIntervalSince(t0) / dur)
                let e = f < 0.5 ? 4 * f * f * f : 1 - pow(-2 * f + 2, 3) / 2
                self?.put(CGPoint(x: from.x + (to.x - from.x) * e, y: from.y + (to.y - from.y) * e))
                if f >= 1 { t.invalidate() }
            }
        case "hidepointer": pointer.orderOut(nil)
        case "keys":
            let l = NSTextField(labelWithString: c.count > 1 ? c[1] : "")
            l.font = .systemFont(ofSize: 22, weight: .semibold); l.textColor = .white; l.sizeToFit()
            let box = NSView(frame: NSRect(x: 0, y: 0, width: l.frame.width + 44, height: 52))
            box.wantsLayer = true
            box.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.88).cgColor; box.layer?.cornerRadius = 14
            l.setFrameOrigin(NSPoint(x: 22, y: 13)); box.addSubview(l)
            let w = window.frame
            caps.setFrame(NSRect(x: w.minX + 72, y: w.minY + 28, width: box.frame.width, height: 52), display: true)
            caps.contentView = box; caps.orderFrontRegardless()
        case "keysoff": caps.orderOut(nil)
        case "size" where n.count == 2:
            window.setContentSize(NSSize(width: n[0], height: n[1]))
        case "load":
            if c.count > 1 { web.loadFileURL(URL(fileURLWithPath: c[1]), allowingReadAccessTo: URL(fileURLWithPath: c[1]).deletingLastPathComponent()) }
        default: break
        }
    }
}
let app = NSApplication.shared
let stage = Stage()
app.delegate = stage
app.setActivationPolicy(.regular)
app.run()
