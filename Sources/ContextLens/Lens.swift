import AppKit
import SwiftUI

// MARK: - Model

struct Turn: Identifiable {
    let id = UUID()
    var question: String?
    var markdown = ""
}

struct Source: Identifiable, Hashable {
    var id: String { url }
    let url: String
    let title: String
    var domain: String {
        (URL(string: url)?.host ?? url).replacingOccurrences(of: "www.", with: "")
    }
}

@MainActor
final class LensViewModel: ObservableObject {
    @Published var turns: [Turn] = []
    @Published var status = ""
    @Published var isWorking = false
    @Published var error: String?
    @Published var sources: [Source] = []
    @Published var contextSummary = ""

    private var task: Task<Void, Never>?
    private var client: ClaudeClient?
    private var history: [[String: Any]] = []
    private var stopReason: String?
    private var searchResults: [Source] = []
    private var started = Date()
    private var firstSearchMs = -1, firstTextMs = -1, searches = 0
    private var usage = Usage()
    /// A run is in flight and hasn't been recorded in the health metrics yet.
    private var runOpen = false
    /// Where the lookup came from, for the health metrics: tap, underline, stacked or page.
    var metricsSource = "tap"
    /// At least one answer in this card finished with text.
    private(set) var answered = false
    /// Called once the answer ends (finished or failed). Used by the debug harness.
    var onDone: ((LensViewModel) -> Void)?

    func showReading() {
        cancel()
        turns = [Turn()]
        sources = []
        error = nil
        contextSummary = "Reading the screen…"
        status = "Reading…"
        isWorking = true
    }

    func showError(_ message: String) {
        showError(message, kind: nil)
    }

    private func showError(_ message: String, kind: String?, status httpStatus: Int? = nil) {
        if runOpen { recordRun(outcome: "error", errorKind: kind ?? "other", status: httpStatus) }
        isWorking = false
        status = ""
        error = message
        onDone?(self)
    }

    func start(context: CapturedContext, client: ClaudeClient) {
        cancel()
        self.client = client
        turns = [Turn()]
        sources = []
        error = nil
        contextSummary = context.summaryLine
        history = [["role": "user", "content": Prompt.userContent(for: context)]]
        run()
    }

    func ask(_ question: String) {
        let q = question.trimmed
        guard !q.isEmpty, !isWorking, let last = turns.last, !last.markdown.isEmpty else { return }
        history.append(["role": "assistant", "content": last.markdown])
        history.append(["role": "user", "content": q])
        turns.append(Turn(question: q))
        run()
    }

    var copyText: String {
        turns.map { t in (t.question.map { "Q: \($0)\n\n" } ?? "") + t.markdown }.joined(separator: "\n\n")
    }

    func cancel() {
        if runOpen { recordRun(outcome: "cancelled") }
        task?.cancel()
        task = nil
        isWorking = false
    }

    private func run() {
        guard let client else { return }
        isWorking = true
        status = "Thinking…"
        started = Date()
        firstSearchMs = -1; firstTextMs = -1; searches = 0
        usage = Usage()
        runOpen = true
        stopReason = nil
        searchResults = []
        let messages = history
        task = Task { [weak self] in
            do {
                try await client.stream(system: Prompt.system, messages: messages) { ev in
                    self?.handle(ev)
                }
                self?.finish()
            } catch is CancellationError {
            } catch let e as URLError where e.code == .cancelled {
            } catch {
                self?.showError(error.localizedDescription, kind: ClaudeError.kind(of: error),
                                status: (error as? ClaudeError)?.status)
            }
        }
    }

    private func finish() {
        isWorking = false
        status = ""
        // No inline citations: show the top pages the search found, so facts stay traceable.
        if sources.isEmpty { sources = Array(searchResults.prefix(4)) }
        let empty = turns.last?.markdown.trimmed.isEmpty ?? true
        switch stopReason {
        case "refusal":
            error = "Claude declined to answer this one."
        case "max_tokens" where empty:
            error = "The answer ran out of room before it started. Try again, or pick a faster model in Settings."
        case "pause_turn" where empty:
            error = "The web search took too long. Try again."
        default:
            if empty { error = "No answer came back. Try again." }
        }
        let outcome: String
        switch stopReason {
        case "refusal": outcome = "refusal"
        case "max_tokens" where empty: outcome = "max_tokens"
        case "pause_turn" where empty: outcome = "pause_turn"
        default: outcome = empty ? "empty" : "ok"
        }
        if !empty { answered = true }
        recordRun(outcome: outcome)
        onDone?(self)
    }

    /// One finished (or failed, or abandoned) answer, for the Health pane.
    private func recordRun(outcome: String, errorKind: String? = nil, status: Int? = nil) {
        runOpen = false
        let model = client?.model ?? ""
        var f: [String: Any] = [
            "outcome": outcome, "model": model,
            "source": turns.count > 1 ? "follow-up" : metricsSource,
            "app": appName,
            "firstSearchMs": firstSearchMs, "firstTextMs": firstTextMs,
            "totalMs": Int(Date().timeIntervalSince(started) * 1000),
            "searches": searches, "sources": sources.count,
            "chars": turns.last?.markdown.count ?? 0,
            "cost": Pricing.cost(model: model, usage: usage),
        ]
        f.merge(usage.fields) { _, new in new }
        if let errorKind { f["errorKind"] = errorKind }
        if let status { f["status"] = status }
        if let kind = Self.entityKind(in: turns.first?.markdown ?? "") { f["kind"] = kind }
        Metrics.shared.record("card", f)
    }

    /// The app the lookup started in (from the context summary "App · “term”").
    private var appName: String {
        contextSummary.components(separatedBy: " · ").first ?? ""
    }

    /// The entity type from the card's "_type · identity_" line ("person", "company", …).
    static func entityKind(in markdown: String) -> String? {
        for line in markdown.split(separator: "\n").prefix(4) {
            let l = line.trimmingCharacters(in: .whitespaces)
            guard l.hasPrefix("_") || l.hasPrefix("*") else { continue }
            let inner = l.trimmingCharacters(in: CharacterSet(charactersIn: "_* "))
            let kind = (inner.components(separatedBy: " · ").first ?? inner)
                .trimmingCharacters(in: .whitespaces).lowercased()
            if !kind.isEmpty, kind.count <= 24 { return kind }
        }
        return nil
    }

    private func handle(_ ev: StreamEvent) {
        guard !turns.isEmpty else { return }
        let i = turns.count - 1
        switch ev {
        case .text(let t):
            if firstTextMs < 0, !t.trimmed.isEmpty { firstTextMs = Int(Date().timeIntervalSince(started) * 1000) }
            turns[i].markdown += t
            status = "Writing…"
        case .searching:
            // Anything written before a search is preamble; the card comes after.
            turns[i].markdown = ""
            searches += 1
            if firstSearchMs < 0 { firstSearchMs = Int(Date().timeIntervalSince(started) * 1000) }
            firstTextMs = -1   // text before a search is preamble
            status = "Searching the web…"
        case .stopped(let reason):
            stopReason = reason
            let n = turns[i].markdown.count, src = sources.count
            let total = Int(Date().timeIntervalSince(started) * 1000)
            lensLog.notice("stop_reason=\(reason, privacy: .public) sources=\(src) chars=\(n) timing: search1=\(self.firstSearchMs)ms searches=\(self.searches) firstText=\(self.firstTextMs)ms total=\(total)ms")
        case .searchResult(let url, let title):
            if !searchResults.contains(where: { $0.url == url }) {
                searchResults.append(Source(url: url, title: title))
            }
        case .usage(let u):
            usage = u
        case .citation(let url, let title):
            if sources.count < 6, !sources.contains(where: { $0.url == url }) {
                sources.append(Source(url: url, title: title))
            }
        }
    }
}

// MARK: - Panel

final class LensPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Anything that lives in the card stack.
@MainActor
protocol StackCard: AnyObject {
    var panel: LensPanel { get }
    var pinned: Bool { get set }
    /// The app the lookup started in: the card shows only while that app is frontmost.
    var originPID: pid_t? { get set }
    func stop()
}

@MainActor
func makeCardPanel(size: NSSize) -> LensPanel {
    let panel = LensPanel(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable],
                          backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isMovableByWindowBackground = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        panel.standardWindowButton(button)?.isHidden = true
    }
    return panel
}

/// One floating card: its panel and its conversation.
@MainActor
final class LensCard: StackCard {
    let vm = LensViewModel()
    let panel: LensPanel
    /// Set once the user drags the card: then it stays until closed (Esc / ×), even on outside clicks.
    var pinned = false
    var originPID: pid_t?
    let openedAt = Date()
    /// Pages previewed from this card's sources (for the health metrics).
    var previews = 0

    init(size: NSSize, onClose: @escaping (StackCard) -> Void, onPreview: @escaping (LensCard, URL, String) -> Void) {
        panel = makeCardPanel(size: size)
        panel.contentView = NSHostingView(rootView: LensView(vm: vm,
                                                             onClose: { [weak self] in if let self { onClose(self) } },
                                                             onDrag: { [weak self] in self?.pinned = true },
                                                             onPreview: { [weak self] url, title in
                                                                 if let self { onPreview(self, url, title) }
                                                             }))
    }

    func stop() { vm.cancel() }
}

/// Manages a stack of cards. A lookup started from inside a card opens a new card cascaded on top of it;
/// a lookup started anywhere else replaces the cards that haven't been dragged.
@MainActor
final class LensController {
    private var cards: [StackCard] = []         // bottom → top
    private let previewSize = NSSize(width: 560, height: 680)
    private var keyMonitor: Any?
    private let panelSize = NSSize(width: 400, height: 440)
    private let cascade: CGFloat = 32
    private var activationObserver: NSObjectProtocol?

    init() {
        // Cards belong to the app where the lookup started: hide them when another app comes forward,
        // show them again when that app is back. Clicking a card doesn't activate us, so it doesn't count.
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated { self?.appActivated(pid) }
        }
    }

    private func appActivated(_ pid: pid_t) {
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        for card in cards {
            if card.originPID == nil || card.originPID == pid {
                if !card.panel.isVisible { card.panel.orderFront(nil) }
            } else if card.panel.isVisible {
                card.panel.orderOut(nil)
            }
        }
    }

    /// `override` (top-left screen coordinates) and `captureOnly` come from the debug harness.
    func trigger(at override: CGPoint? = nil, captureOnly: Bool = false, openSettings: @escaping () -> Void) {
        let debug = override != nil
        let settings = AppSettings.shared
        guard let apiKey = settings.apiKey, !apiKey.isEmpty else {
            openSettings()
            return
        }

        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        let mouse = override.map { NSPoint(x: $0.x, y: primaryHeight - $0.y) }
            ?? NSEvent.mouseLocation                             // Cocoa: bottom-left origin
        let point = CGPoint(x: mouse.x, y: primaryHeight - mouse.y) // CG/AX: top-left origin
        let front = NSWorkspace.shared.frontmostApplication
        let frontPID = front?.processIdentifier
        let frontName = front?.localizedName ?? "Unknown app"
        let includeShot = settings.includeScreenshot
        let client = ClaudeClient(apiKey: apiKey, model: settings.model, webSearch: settings.webSearch)

        // Pointing at one of our own cards? Then look up the text selected inside it.
        let under = cards.last { $0.panel.isVisible && $0.panel.frame.contains(mouse) }
        let parent = under as? LensCard
        let webUnder = under as? WebCard
        let origin = under?.originPID ?? frontPID

        let t0 = Date()
        Task {
            var ctx: CapturedContext
            if let parent {
                let atPoint = await Task.detached { ContextCapture.pointInfo(at: point) }.value
                ctx = captureFromCard(parent, point: point, atPoint: atPoint)
            } else if let webUnder {
                // Looking something up on a previewed page: ask the page itself, and keep the stack.
                if let fromPage = await webUnder.inspect(at: mouse) {
                    ctx = fromPage
                } else {
                    // Not scriptable (e.g. a PDF): accessibility, then copying the selection.
                    let me = ProcessInfo.processInfo.processIdentifier
                    ctx = await Task.detached {
                        ContextCapture.captureText(at: point, frontPID: me, frontName: "Context Lens preview")
                    }.value
                }
                ctx.cursorPoint = point
            } else {
                // Read the text first, while nothing of ours covers the cursor.
                ctx = await Task.detached {
                    ContextCapture.captureText(at: point, frontPID: frontPID, frontName: frontName)
                }.value
                closeUnpinned(origin: origin)
            }

            if captureOnly {
                DebugHarness.report(ctx, outcome: "captured")
                return
            }
            let captureMs = Int(Date().timeIntervalSince(t0) * 1000)
            let source = parent != nil ? "stacked" : webUnder != nil ? "page" : "tap"
            func recordCapture(_ outcome: String) {
                Metrics.shared.record("capture", [
                    "outcome": outcome, "ms": captureMs, "source": source, "app": ctx.appName,
                    "how": ctx.selection != nil ? "selection" : ctx.hoveredWord != nil ? "word"
                        : ctx.elementText != nil ? "element" : ctx.pageText != nil ? "page" : "none",
                    "wordSource": ctx.wordSource,
                ])
            }
            // A real hyperlink under the pointer, or text that is itself a URL (selected or hovered).
            let link = (ctx.selection == nil ? ctx.linkURL : nil) ?? URLSniffer.url(for: ctx)
            if let link {
                recordCapture("link")
                if debug { DebugHarness.report(ctx, outcome: "preview", preview: link) }
                // Pointing at a hyperlink: open the page itself rather than a card about it.
                lensLog.notice("link: \(link.absoluteString, privacy: .public)")
                let title = ctx.elementText ?? link.host ?? link.absoluteString
                if let parent {
                    self.preview(link, title: link.host ?? title, from: parent)   // beside the card it came from
                    return
                }
                self.openPreview(link, title: title, owner: nil, origin: origin,
                                 beside: NSRect(x: mouse.x - 1, y: mouse.y - 1, width: 2, height: 2))
                return
            }
            let card = LensCard(size: panelSize,
                                onClose: { [weak self] in self?.close($0) },
                                onPreview: { [weak self] in self?.preview($1, title: $2, from: $0) })
            card.originPID = origin
            card.vm.metricsSource = source
            if debug {
                let captured = ctx
                card.vm.onDone = { DebugHarness.report(captured, outcome: "card", card: $0) }
            }
            cards.append(card)
            card.vm.showReading()
            place(card, near: mouse, above: under)

            if includeShot && under == nil {
                ctx.screenshotJPEG = await ScreenSnapshot.capture(around: point)
            }

            lensLog.notice("""
                capture: ax=\(AXIsProcessTrusted()) screen=\(CGPreflightScreenCaptureAccess()) \
                app=\(ctx.appName, privacy: .public) word=\(ctx.hoveredWord ?? "-", privacy: .public) \
                selection=\(ctx.selection?.count ?? 0) sentence=\(ctx.hoveredSentence?.count ?? 0) \
                element=\(ctx.elementText?.count ?? 0) page=\(ctx.pageText?.count ?? 0) \
                url=\(ctx.url ?? "-", privacy: .public) shot=\(ctx.screenshotJPEG?.count ?? 0) \
                stacked=\(under != nil) cards=\(self.cards.count)
                """)

            if parent != nil && ctx.selection == nil && ctx.hoveredWord == nil {
                recordCapture("card-noword")
                card.vm.showError("Point at a word or select some text in the card, then press \(AppSettings.shared.shortcut.label) again.")
                return
            }
            guard ctx.hasAnyText || ctx.screenshotJPEG != nil else {
                recordCapture(AXIsProcessTrusted() ? "empty" : "no-ax")
                card.vm.showError(AXIsProcessTrusted()
                    ? "Couldn't read anything under the cursor. Try selecting the text first, or allow Screen Recording in Settings so Context Lens can see apps that don't expose text."
                    : "Context Lens needs the Accessibility permission to read text under your cursor. Open System Settings → Privacy & Security → Accessibility and turn on Context Lens.")
                return
            }
            recordCapture("card")
            card.vm.start(context: ctx, client: client)
        }
    }

    /// Opens a card for a context that's already been read (an underlined term). `mouse` is in Cocoa coordinates.
    func lookup(_ ctx: CapturedContext, at mouse: NSPoint, origin: pid_t?, onDone: ((LensViewModel) -> Void)? = nil) {
        let settings = AppSettings.shared
        guard let apiKey = settings.apiKey, !apiKey.isEmpty else { return }
        let client = ClaudeClient(apiKey: apiKey, model: settings.model, webSearch: settings.webSearch)
        closeUnpinned(origin: origin)
        let card = LensCard(size: panelSize,
                            onClose: { [weak self] in self?.close($0) },
                            onPreview: { [weak self] in self?.preview($1, title: $2, from: $0) })
        card.originPID = origin
        card.vm.metricsSource = "underline"
        card.vm.onDone = onDone
        cards.append(card)
        card.vm.showReading()
        place(card, near: mouse, above: nil)
        lensLog.notice("term card: \(ctx.selection ?? "-", privacy: .public)")
        card.vm.start(context: ctx, client: client)
    }

    /// The card showing a lookup, if it's still open.
    func hasOpenCard(summary: String) -> Bool {
        cards.contains { ($0 as? LensCard)?.vm.contextSummary == summary && $0.panel.isVisible }
    }

    /// The selection inside one of our cards, with the card's own text as context.
    private func captureFromCard(_ card: LensCard, point: CGPoint, atPoint: CapturedContext) -> CapturedContext {
        var ctx = CapturedContext()
        ctx.cursorPoint = point
        ctx.appName = "Context Lens"
        ctx.windowTitle = "Context Lens card: \(card.vm.contextSummary)"
        let cardText = card.vm.copyText.trimmed
        if !cardText.isEmpty { ctx.pageText = String(cardText.prefix(4000)) }

        let selected = Clipboard.capture {
            let copy = #selector(NSText.copy(_:))
            if let responder = card.panel.firstResponder, responder.tryToPerform(copy, with: nil) { return }
            NSApp.sendAction(copy, to: nil, from: nil)
        }
        if let s = selected { ctx.selection = String(s.prefix(2000)) }

        // A citation link in the card: the hyperlink under the pointer, or a selection / hovered word
        // that matches a link's label (e.g. "Google Research"), opens the page instead of a new card.
        let links = MarkdownLinks.extract(from: card.vm.copyText)
        lensLog.notice("card links=\(links.count) axLink=\(atPoint.linkURL != nil) word=\(atPoint.hoveredWord ?? "-", privacy: .public) element=\(atPoint.elementText?.count ?? 0)")
        if let sel = ctx.selection?.trimmed.lowercased() {
            if let hit = links.first(where: { $0.label.lowercased() == sel }) {
                ctx.linkURL = hit.url
                ctx.selection = nil     // it's a link to open, not text to look up
            }
        } else if let u = atPoint.linkURL {
            ctx.linkURL = u
        } else if let line = atPoint.elementText {
            // The line under the pointer: its only link, or the link whose label holds the hovered word.
            let inLine = links.filter { line.contains($0.label) }
            if let w = atPoint.hoveredWord?.lowercased(),
               let hit = inLine.first(where: { $0.label.lowercased().contains(w) }) {
                ctx.linkURL = hit.url
            } else if inLine.count == 1, atPoint.hoveredWord == nil {
                ctx.linkURL = inLine[0].url
            }
        }
        // Nothing selected and no link: look up the word under the pointer, with its line as context.
        if ctx.selection == nil, ctx.linkURL == nil, let w = atPoint.hoveredWord {
            ctx.hoveredWord = w
            ctx.hoveredSentence = atPoint.hoveredSentence
            ctx.elementText = atPoint.elementText
        }
        return ctx
    }

    /// Opens a source link in a floating web panel beside the card it came from.
    func preview(_ url: URL, title: String, from owner: LensCard) {
        owner.previews += 1
        openPreview(url, title: title, owner: owner, origin: owner.originPID, beside: owner.panel.frame)
    }

    /// Opens a page in a floating web panel, beside `anchor` (a card's frame, or a small rect at the pointer).
    private func openPreview(_ url: URL, title: String, owner: LensCard?, origin: pid_t?, beside anchor: NSRect) {
        // Already open? Just bring it forward.
        if let owner, let existing = cards.compactMap({ $0 as? WebCard }).first(where: { $0.owner === owner && $0.url == url }) {
            existing.panel.orderFront(nil)
            return
        }
        // One preview per card: replace the previous one unless it was dragged.
        if let owner {
            for old in cards.compactMap({ $0 as? WebCard }) where old.owner === owner && !old.pinned { close(old) }
        }

        let web = WebCard(url: url, title: title, owner: owner, size: previewSize,
                          onClose: { [weak self] in self?.close($0) })
        web.originPID = origin
        cards.append(web)

        let of = anchor
        let vf = (NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main)?.visibleFrame ?? .zero
        let gap: CGFloat = 10
        var x = of.maxX + gap                                       // right of the card…
        if x + previewSize.width > vf.maxX { x = of.minX - gap - previewSize.width }  // …or left of it
        if x < vf.minX { x = of.minX + cascade }                    // …or cascaded on top
        var y = of.maxY - previewSize.height                        // top-aligned with the card
        x = min(max(x, vf.minX), vf.maxX - previewSize.width)
        y = min(max(y, vf.minY), vf.maxY - previewSize.height)
        web.panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: previewSize), display: true)
        if owner != nil {
            web.panel.orderFront(nil)   // don't steal focus from the card you're reading
        } else {
            web.panel.makeKeyAndOrderFront(nil)   // opened by the hotkey: Esc should close it
        }
        installMonitors()
        Metrics.shared.record("preview", ["from": owner != nil ? "card" : "pointer"])
        lensLog.notice("preview: \(url.host ?? "-", privacy: .public)")
    }

    func close(_ card: StackCard) {
        if let lens = card as? LensCard {
            Metrics.shared.record("card_closed", [
                "lifetimeMs": Int(Date().timeIntervalSince(lens.openedAt) * 1000),
                "followUps": max(0, lens.vm.turns.count - 1),
                "pinned": lens.pinned, "previews": lens.previews,
                "answered": lens.vm.answered, "source": lens.vm.metricsSource,
            ])
        }
        card.stop()
        card.panel.orderOut(nil)
        cards.removeAll { $0 === card }
        if let lens = card as? LensCard {
            for web in cards.compactMap({ $0 as? WebCard }) where web.owner === lens && !web.pinned { closeIfPresent(web) }
        }
        if let top = cards.last(where: { $0.panel.isVisible }) {
            top.panel.makeKeyAndOrderFront(nil)   // so the next Esc closes it
        } else if !cards.isEmpty {
            // Only hidden cards from other apps remain; keep the Esc monitor for when they return.
        } else {
            removeMonitors()
        }
    }

    func closeAll() {
        for card in cards { close(card) }
    }

    /// Closes the undragged cards that belong to one app (leaves other apps' cards alone).
    private func closeUnpinned(origin: pid_t?) {
        for card in cards where !card.pinned && card.originPID == origin { close(card) }
    }

    private func closeIfPresent(_ card: StackCard) {
        if cards.contains(where: { $0 === card }) { close(card) }
    }

    private func place(_ card: LensCard, near mouse: NSPoint, above parent: StackCard?) {
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x: CGFloat, y: CGFloat

        if let parent {
            // Cascade down-right from the card it came from, so the old one stays visible behind it.
            let pf = parent.panel.frame
            x = pf.minX + cascade
            y = pf.minY - cascade
            if x + panelSize.width > vf.maxX { x = pf.minX - cascade }
            if y < vf.minY { y = pf.minY + cascade }
        } else {
            // Prefer below-right of the cursor; flip if it would leave the screen.
            let gap: CGFloat = 18
            x = mouse.x + gap
            if x + panelSize.width > vf.maxX { x = mouse.x - gap - panelSize.width }
            y = mouse.y - gap - panelSize.height
            if y < vf.minY { y = mouse.y + gap }
        }
        x = min(max(x, vf.minX), vf.maxX - panelSize.width)
        y = min(max(y, vf.minY), vf.maxY - panelSize.height)

        card.panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: panelSize), display: true)
        card.panel.makeKeyAndOrderFront(nil)
        installMonitors()
    }

    private func installMonitors() {
        // Cards stay put when you click into or switch to other apps; only Esc, ×,
        // or a new lookup from outside the cards (which replaces undragged ones) closes them.
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53 else { return event } // Esc
                Task { @MainActor in
                    guard let self else { return }
                    // Close the card you're in (the key one), else the topmost.
                    let target = self.cards.last { $0.panel.isKeyWindow } ?? self.cards.last { $0.panel.isVisible }
                    if let target { self.close(target) }
                }
                return nil
            }
        }
    }

    private func removeMonitors() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}

// MARK: - Views

struct LensView: View {
    @ObservedObject var vm: LensViewModel
    var onClose: () -> Void
    var onDrag: () -> Void = {}
    var onPreview: (URL, String) -> Void = { _, _ in }
    @State private var followUp = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(vm.turns) { turn in
                        if let q = turn.question {
                            Text("↳ \(q)").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        if turn.markdown.isEmpty && vm.isWorking && turn.id == vm.turns.last?.id {
                            Text(vm.status).foregroundStyle(.secondary).font(.callout)
                        } else {
                            MarkdownBlock(text: turn.markdown)
                        }
                    }
                    if let error = vm.error {
                        Text(error).foregroundStyle(.red).font(.callout)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !vm.sources.isEmpty {
                Divider()
                sources
            }
            Divider()
            TextField("Ask a follow-up…", text: $followUp)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .disabled(vm.isWorking)
                .onSubmit {
                    vm.ask(followUp)
                    followUp = ""
                }
        }
        .frame(minWidth: 320, minHeight: 240)
        .environment(\.openURL, OpenURLAction { url in
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .systemAction }
            onPreview(url, url.host ?? url.absoluteString)
            return .handled
        })
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle.magnifyingglass").foregroundStyle(.secondary)
            Text(vm.contextSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if vm.isWorking {
                ProgressView().controlSize(.small)
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(vm.copyText, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.plain)
            .help("Copy")
            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .help("Close (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(WindowDragArea(onDrag: onDrag))
        .help("Drag to move")
    }

    private var sources: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(vm.sources) { s in
                    if let url = URL(string: s.url) {
                        Link(s.domain, destination: url)
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                            .overlay(HoverArea(delay: AppSettings.shared.hoverDelay) {
                                if AppSettings.shared.hoverPreviews { onPreview(url, s.title) }
                            })
                            .help(s.title)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }
}

/// Fires after the pointer rests on a view for `delay` seconds. Works in our non-activating panels,
/// which don't get SwiftUI hover events while another app is active. Doesn't block clicks.
struct HoverArea: NSViewRepresentable {
    var delay: TimeInterval
    var action: () -> Void

    func makeNSView(context: Context) -> HoverView {
        let v = HoverView()
        v.delay = delay
        v.action = action
        return v
    }

    func updateNSView(_ v: HoverView, context: Context) {
        v.delay = delay
        v.action = action
    }

    final class HoverView: NSView {
        var delay: TimeInterval = 0.4
        var action: () -> Void = {}
        private var pending: DispatchWorkItem?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }
        override func mouseEntered(with event: NSEvent) {
            pending?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.action() }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        override func mouseExited(with event: NSEvent) {
            pending?.cancel()
            pending = nil
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }   // let clicks reach the link
    }
}

/// Inline Markdown links ([label](url)) in a card's text.
enum MarkdownLinks {
    private static let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#)

    static func extract(from text: String) -> [(label: String, url: URL)] {
        let ns = text as NSString
        return (regex?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? []).compactMap { m in
            guard let u = URL(string: ns.substring(with: m.range(at: 2))) else { return nil }
            return (ns.substring(with: m.range(at: 1)), u)
        }
    }
}

/// Lets the user drag the card by its header (SwiftUI content doesn't support background dragging).
struct WindowDragArea: NSViewRepresentable {
    var onDrag: () -> Void

    func makeNSView(context: Context) -> DragView {
        let v = DragView()
        v.onDrag = onDrag
        return v
    }

    func updateNSView(_ nsView: DragView, context: Context) {
        nsView.onDrag = onDrag
    }

    final class DragView: NSView {
        var onDrag: () -> Void = {}
        override func mouseDown(with event: NSEvent) {
            onDrag()
            window?.performDrag(with: event)
        }
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }
    }
}

/// Line-based Markdown renderer that copes with partial (streaming) text.
struct MarkdownBlock: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, raw in
                line(raw)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func line(_ raw: String) -> some View {
        let l = raw.trimmed
        if l.isEmpty || l == "---" {
            EmptyView()
        } else if l.hasPrefix("# ") {
            inline(String(l.dropFirst(2))).font(.title3.weight(.semibold))
        } else if l.hasPrefix("#") {
            inline(l.drop(while: { $0 == "#" }).trimmed).font(.headline)
        } else if l.hasPrefix("- ") || l.hasPrefix("* ") || l.hasPrefix("• ") {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("•").foregroundStyle(.secondary)
                inline(String(l.dropFirst(2)))
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if l.hasPrefix("_") && l.hasSuffix("_") && l.count > 2 {
            inline(l).font(.callout).foregroundStyle(.secondary)
        } else {
            inline(l).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func inline(_ s: String) -> Text {
        if let a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(a)
        }
        return Text(s)
    }
}
