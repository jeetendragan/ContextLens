import AppKit
import SwiftUI

/// `ContextLens --render-card <out.png> [light|dark]`: draws a card with sample content to a PNG and exits.
/// For design reviews without the hotkey, an API call or an unlocked screen.
@MainActor
enum CardRender {
    /// `ContextLens --local-test <model> <term> <page text>`: what an open source model answers, without the screen.
    private static func localTest(_ a: [String]) {
        Task { @MainActor in
            do {
                var ctx = CapturedContext()
                ctx.appName = "Safari"; ctx.hoveredWord = a[1]; ctx.pageText = a[2]
                ctx.hoveredSentence = a[2].components(separatedBy: ". ").first { $0.contains(a[1]) }
                let t0 = Date()
                var card = "", urls: [String] = [], first = 0.0
                try await OllamaClient(model: a[0], webSearch: true).stream(system: Prompt.system, messages: [["role": "user", "content": Prompt.userContent(for: ctx)]]) { e in
                    switch e {
                    case .text(let s): if card.isEmpty { first = Date().timeIntervalSince(t0) }; card += s
                    case .searching: card = ""
                    case .searchResult(let u, _): urls.append(u)
                    default: break
                    }
                }
                print(card, "\nsources:", urls, "\nfirst text \(first)s, total \(Date().timeIntervalSince(t0))s\n")
                let t1 = Date(), args0 = CommandLine.arguments
                let parser = TermFinder.LineParser(text: a[2]) { print("-", $0.text, "|", $0.kind, "|", $0.gloss) }
                try await OllamaClient(model: a[0], webSearch: false).stream(system: TermFinder.system(limit: 12), messages: [["role": "user", "content": "App: Safari\n\nVisible text:\n\(a[2])"]], overrides: ["max_tokens": 1800]) { e in
                    if case .text(let s) = e { parser.feed(s); if args0.contains("raw") { print(s, terminator: "") } }
                }
                parser.flush()
                print("terms \(Date().timeIntervalSince(t1))s")
            } catch { print("error:", error.localizedDescription) }
            exit(0)
        }
        NSApplication.shared.run()
    }

    static func runIfAsked() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--eval"), args.count > i + 3 {
            Task { @MainActor in
                do { try await ModelEval.run(cases: args[i + 1], out: args[i + 2], model: args[i + 3], runs: args.count > i + 4 ? Int(args[i + 4]) ?? 1 : 1) }
                catch { print("error:", error.localizedDescription) }
                SearXNG.stop()
                exit(0)
            }
            NSApplication.shared.run()
        }
        // --search-test <provider> <query>: what Settings' Test button does. Add -customSearchURL "…" and so on for the custom one.
        if let i = args.firstIndex(of: "--search-test"), args.count > i + 2, let p = SearchProvider(rawValue: args[i + 1]) {
            Task { @MainActor in
                do { for h in try await p.search(args[i + 2]) { print(h.title, "|", h.url, "|", h.text.prefix(80)) } }
                catch { print("error:", error.localizedDescription) }
                SearXNG.stop()
                exit(0)
            }
            NSApplication.shared.run()
        }
        if let i = args.firstIndex(of: "--local-test"), args.count > i + 3 { localTest(Array(args[(i + 1)...])) }
        guard let i = args.firstIndex(of: "--render-card"), i + 1 < args.count else { return }
        let out = URL(fileURLWithPath: args[i + 1])
        let extra = Set(args.dropFirst(i + 2))
        let dark = extra.contains("dark")
        GlassBackground.withinWindow = true
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

        let vm = LensViewModel()
        vm.contextSummary = "Safari · “Jensen Huang”"
        vm.turns = [Turn(markdown: """
            # Jensen Huang
            _Person · Co-founder and CEO of Nvidia_
            Huang has led Nvidia since founding it in 1993, steering it from gaming graphics to the chips behind most AI training. He announced the Rubin platform at this week's keynote.
            - **Role:** President and CEO, Nvidia (since 1993)
            - **Known for:** GPUs, CUDA, Nvidia's pivot to AI data centers
            - **Prominence:** Runs one of the world's most valuable companies
            - **Recent:** Unveiled Rubin chips; Nvidia shares rose after the event
            **In this context:** The article credits his keynote for the jump in Nvidia's stock.
            """)]
        vm.sources = [Source(url: "https://www.nvidia.com/en-us/about-nvidia/board-of-directors/jensen-huang/", title: "Jensen Huang | NVIDIA"),
                      Source(url: "https://en.wikipedia.org/wiki/Jensen_Huang", title: "Jensen Huang - Wikipedia"),
                      Source(url: "https://www.reuters.com/technology/", title: "Reuters")]

        if extra.contains("listening") {
            vm.voice.debugShow(transcript: "Who succeeded him as CEO and when", level: 0.6)
        }
        if extra.contains("loading") {
            vm.turns = [Turn()]
            vm.sources = []
            vm.isWorking = true
            vm.status = "Searching the web…"
        }

        let size = NSSize(width: 420, height: 510)
        let pad: CGFloat = 40
        // A backdrop like a page behind the card, so the material and shadow show.
        let root = ZStack {
            LinearGradient(colors: dark ? [Color(white: 0.16), Color(white: 0.10)] : [Color(white: 0.97), Color(red: 0.90, green: 0.92, blue: 0.96)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(0..<14, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.08))
                        .frame(width: [380, 420, 300, 440, 360][i % 5], height: 8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(24)
            LensView(vm: vm, onClose: {})
                .frame(width: size.width, height: size.height)
                .modifier(CardChrome())
        }
        .frame(width: size.width + pad * 2, height: size.height + pad * 2)

        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: size.width + pad * 2, height: size.height + pad * 2)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = app.appearance
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        // Retina: redraw at 2x.
        let scaled = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * 2), pixelsHigh: Int(host.bounds.height * 2),
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        scaled.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: scaled)
        try? scaled.representation(using: .png, properties: [:])?.write(to: out)
        exit(0)
    }
}

/// What the window adds around the card in the app (rounded corners, shadow). The render draws it itself.
struct CardChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(0.22), radius: 22, y: 10)
    }
}
