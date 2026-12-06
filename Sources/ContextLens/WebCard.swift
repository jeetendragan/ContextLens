import AppKit
import SwiftUI
import WebKit

/// A source page shown in a floating panel next to its card.
@MainActor
final class WebCard: NSObject, StackCard, WKNavigationDelegate {
    let panel: LensPanel
    let url: URL
    weak var owner: LensCard?
    var pinned = false
    var originPID: pid_t?
    var source: SourceKey?
    private let webView: WKWebView
    private let state = WebState()

    init(url: URL, title: String, owner: LensCard?, size: NSSize, onClose: @escaping (StackCard) -> Void) {
        self.url = url
        self.owner = owner
        panel = makeCardPanel(size: size)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        state.title = title
        state.host = (url.host ?? url.absoluteString).replacingOccurrences(of: "www.", with: "")
        super.init()
        webView.navigationDelegate = self
        panel.contentView = NSHostingView(rootView: WebPreviewView(
            state: state, webView: webView,
            onClose: { [weak self] in if let self { onClose(self) } },
            onDrag: { [weak self] in self?.pinned = true },
            onOpenInBrowser: { [weak self] in
                if let u = self?.webView.url ?? self?.url { NSWorkspace.shared.open(u) }
            }))
        webView.load(URLRequest(url: url))
    }

    func stop() { webView.stopLoading() }

    /// What's under a screen point in this page, read with JavaScript (our own web view, so no AX needed):
    /// selection, word, its paragraph, an enclosing link, plus the page title, URL and text.
    /// Returns nil when the page can't be scripted (e.g. a PDF).
    func inspect(at screenPoint: NSPoint) async -> CapturedContext? {
        let inWindow = panel.convertPoint(fromScreen: screenPoint)
        let p = webView.convert(inWindow, from: nil)          // WKWebView is flipped: top-left origin, CSS px
        let js = """
        (function(x, y) {
          const sel = String(window.getSelection() || '').trim();
          let word = '', block = '', href = '';
          const el = document.elementFromPoint(x, y);
          const a = el && el.closest ? el.closest('a[href]') : null;
          if (a) href = a.href;
          const r = document.caretRangeFromPoint ? document.caretRangeFromPoint(x, y) : null;
          if (r && r.startContainer && r.startContainer.nodeType === 3) {
            const t = r.startContainer.textContent; let s = r.startOffset, e = r.startOffset;
            const w = c => /[\\p{L}\\p{N}_'’.\\-]/u.test(c);
            while (s > 0 && w(t[s - 1])) s--;
            while (e < t.length && w(t[e])) e++;
            word = t.slice(s, e).replace(/^[.'’\\-]+|[.'’\\-]+$/g, '');
            const host = r.startContainer.parentElement;
            const b = host && host.closest ? (host.closest('p,li,td,th,dd,blockquote,h1,h2,h3,h4,h5,h6') || host) : null;
            block = b ? (b.innerText || t) : t;
          } else if (el) {
            block = (el.innerText || '').slice(0, 1500);
          }
          return JSON.stringify({ sel, word, block: block.slice(0, 2000), href,
                                  title: document.title, url: location.href,
                                  page: ((document.body && document.body.innerText) || '').slice(0, 4000) });
        })(\(p.x), \(p.y))
        """
        guard let raw = try? await webView.evaluateJavaScript(js) as? String,
              let data = raw.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return nil }

        var ctx = CapturedContext()
        ctx.appName = "Context Lens preview"
        ctx.windowTitle = o["title"]
        ctx.url = o["url"]
        func nonEmpty(_ k: String) -> String? { o[k].flatMap { $0.trimmed.isEmpty ? nil : $0.trimmed } }
        if let s = nonEmpty("sel") { ctx.selection = String(s.prefix(2000)) }
        if let w = nonEmpty("word") { ctx.hoveredWord = w }
        if let b = nonEmpty("block") {
            ctx.elementText = String(b.prefix(1500))
            if let w = ctx.hoveredWord {
                let r = (b as NSString).range(of: w)
                ctx.hoveredSentence = TextUtil.sentence(in: b, at: r.location == NSNotFound ? 0 : r.location)
            }
        }
        if let pg = nonEmpty("page") { ctx.pageText = pg }
        if let h = nonEmpty("href"), let u = URL(string: h), let sc = u.scheme?.lowercased(), sc == "http" || sc == "https" {
            ctx.linkURL = u
        }
        // A PDF or blank page gives nothing useful: let the caller fall back.
        guard ctx.selection != nil || ctx.hoveredWord != nil || ctx.linkURL != nil else { return nil }
        return ctx
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in self.state.loading = true }
    }
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.state.loading = false
            if let t = webView.title, !t.isEmpty { self.state.title = t }
            if let h = webView.url?.host { self.state.host = h.replacingOccurrences(of: "www.", with: "") }
        }
    }
    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.state.loading = false }
    }
    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.state.loading = false
            self.state.error = error.localizedDescription
        }
    }
}

@MainActor
final class WebState: ObservableObject {
    @Published var title = ""
    @Published var host = ""
    @Published var loading = true
    @Published var error: String?
}

struct WebPreviewView: View {
    @ObservedObject var state: WebState
    let webView: WKWebView
    var onClose: () -> Void
    var onDrag: () -> Void
    var onOpenInBrowser: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "globe").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.title).font(.caption.weight(.semibold)).lineLimit(1)
                    Text(state.host).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if state.loading { ProgressView().controlSize(.small) }
                Button(action: onOpenInBrowser) { Image(systemName: "safari") }
                    .buttonStyle(.plain).help("Open in your browser")
                Button(action: onClose) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Close (Esc)")
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(WindowDragArea(onDrag: onDrag))
            Divider()
            ZStack {
                WebViewHost(webView: webView)
                if let e = state.error {
                    Text(e).foregroundStyle(.red).font(.callout).padding()
                }
            }
        }
        .frame(minWidth: 360, minHeight: 300)
    }
}

struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
