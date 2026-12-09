import AppKit
import SwiftUI

/// `ContextLens --render-card <out.png> [light|dark]`: draws a card with sample content to a PNG and exits.
/// For design reviews without the hotkey, an API call or an unlocked screen.
@MainActor
enum CardRender {
    static func runIfAsked() {
        let args = CommandLine.arguments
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
