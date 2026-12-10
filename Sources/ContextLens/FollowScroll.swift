import AppKit
import SwiftUI

/// Put inside a ScrollView: keeps its end in view while `active`, as text streams in.
/// Scrolling up by hand stops it, scrolling back to the end resumes it, and a new `run` starts over.
struct FollowScroll: NSViewRepresentable {
    var active: Bool
    /// Changes with each new answer.
    var run: Int

    func makeNSView(context: Context) -> FollowView { FollowView() }

    func updateNSView(_ v: FollowView, context: Context) {
        if v.run != run {
            v.run = run
            v.atEnd = true
        }
        if v.active && !active {
            // Let the last lines and the sources row lay out before letting go.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak v] in
                guard let v, v.run == run else { return }
                v.active = v.wantsActive
            }
        } else {
            v.active = active
        }
        v.wantsActive = active
        v.follow()
    }

    final class FollowView: NSView {
        var active = false
        var wantsActive = false
        var atEnd = true
        var run = 0
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard window != nil, let scroll = enclosingScrollView, let doc = scroll.documentView else { return }
            func on(_ name: Notification.Name, _ object: NSView, _ run: @escaping @MainActor () -> Void) {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { _ in
                    MainActor.assumeIsolated { run() }
                })
            }
            doc.postsFrameChangedNotifications = true
            scroll.contentView.postsFrameChangedNotifications = true
            on(NSView.frameDidChangeNotification, doc) { [weak self] in self?.follow() }                  // more text
            on(NSView.frameDidChangeNotification, scroll.contentView) { [weak self] in self?.follow() }   // less room
            // Only the user's own scrolling posts these; ours doesn't.
            for name in [NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
                on(name, scroll) { [weak self] in
                    guard let self else { return }
                    self.atEnd = self.distanceToEnd < 24
                }
            }
        }

        private var endY: CGFloat {
            guard let scroll = enclosingScrollView, let doc = scroll.documentView else { return 0 }
            return doc.isFlipped ? max(0, doc.frame.height - scroll.contentView.bounds.height) : 0
        }

        private var distanceToEnd: CGFloat {
            guard let scroll = enclosingScrollView else { return 0 }
            return abs(endY - scroll.contentView.bounds.origin.y)
        }

        func follow() {
            guard active, atEnd, let scroll = enclosingScrollView, distanceToEnd > 0.5 else { return }
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: endY))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
}
