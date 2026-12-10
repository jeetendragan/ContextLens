import AppKit
import SwiftUI

// MARK: - Entity kind (drives the card's accent)

/// What the card is about, read from its `_type · identity_` line. Gives the card its accent colour and glyph.
struct EntityKind: Equatable {
    let label: String
    let symbol: String
    let color: Color

    static let generic = EntityKind(label: "", symbol: "sparkle", color: Color(red: 0.42, green: 0.40, blue: 0.95))

    static func from(type raw: String) -> EntityKind {
        let t = raw.lowercased()
        func has(_ words: String...) -> Bool { words.contains { t.contains($0) } }
        let label = raw.trimmingCharacters(in: .whitespaces)
        if has("investor", "venture", "fund", "vc ", "angel") {
            return .init(label: label, symbol: "chart.line.uptrend.xyaxis", color: Color(red: 0.13, green: 0.66, blue: 0.43))
        }
        if has("person", "people", "founder", "ceo", "politician", "author", "artist", "athlete", "actor", "journalist") {
            return .init(label: label, symbol: "person.fill", color: Color(red: 0.31, green: 0.45, blue: 0.98))
        }
        if has("company", "startup", "org", "agency", "institution", "university", "brand", "bank", "nonprofit") {
            return .init(label: label, symbol: "building.2.fill", color: Color(red: 0.05, green: 0.62, blue: 0.70))
        }
        if has("restaurant", "café", "cafe", "bar", "shop", "venue", "hotel", "food") {
            return .init(label: label, symbol: "fork.knife", color: Color(red: 0.96, green: 0.50, blue: 0.16))
        }
        if has("place", "city", "country", "region", "neighbourhood", "neighborhood", "location") {
            return .init(label: label, symbol: "mappin.and.ellipse", color: Color(red: 0.92, green: 0.33, blue: 0.30))
        }
        if has("product", "app", "software", "device", "chip", "model", "repo", "library", "tool") {
            return .init(label: label, symbol: "shippingbox.fill", color: Color(red: 0.62, green: 0.36, blue: 0.95))
        }
        if has("event", "conference", "election", "launch") {
            return .init(label: label, symbol: "calendar", color: Color(red: 0.90, green: 0.30, blue: 0.48))
        }
        if has("paper", "book", "film", "movie", "show", "album", "song", "article", "work") {
            return .init(label: label, symbol: "book.closed.fill", color: Color(red: 0.75, green: 0.52, blue: 0.24))
        }
        if has("term", "concept", "acronym", "jargon", "definition", "idea", "law", "protocol") {
            return .init(label: label, symbol: "text.book.closed.fill", color: Color(red: 0.85, green: 0.35, blue: 0.75))
        }
        return .init(label: label, symbol: EntityKind.generic.symbol, color: EntityKind.generic.color)
    }
}

/// The card's Markdown, split into the parts the layout gives their own look.
struct CardContent {
    var title: String?
    var kind: EntityKind?
    var identity: String?
    var body: [String] = []      // everything else, line by line

    init(_ markdown: String) {
        var lines = markdown.components(separatedBy: "\n")
        // `# Name`
        if let i = lines.firstIndex(where: { !$0.trimmed.isEmpty }), lines[i].trimmed.hasPrefix("# ") {
            title = String(lines[i].trimmed.dropFirst(2))
            lines.remove(at: i)
            // `_type · identity_` right after it
            if let j = lines.firstIndex(where: { !$0.trimmed.isEmpty }) {
                let l = lines[j].trimmed
                if l.hasPrefix("_"), l.count > 1 {
                    let parts = Self.typeLine(l)
                    kind = EntityKind.from(type: parts[0])
                    identity = parts.count > 1 ? parts.dropFirst().joined(separator: " · ") : nil
                    lines.remove(at: j)
                }
            }
        }
        body = lines
    }

    /// `_type · identity_` split into its parts. Tolerates a model that copies the format's
    /// placeholder brackets ("<concept>") or puts a full stop after the closing underscore.
    static func typeLine(_ line: String) -> [String] {
        line.replacingOccurrences(of: #"[_*>]+\.?\s*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_* "))
            .components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<>_* ")) }
    }
}

// MARK: - Glass

/// Native frosted material behind the card. Stays "active" even though the panel never becomes main.
struct GlassBackground: NSViewRepresentable {
    /// Offscreen renders can't see behind the window: blend within it instead.
    static var withinWindow = false
    var material: NSVisualEffectView.Material = .popover

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = Self.withinWindow ? .withinWindow : .behindWindow
        v.state = .active
        v.isEmphasized = true
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material }
}

// MARK: - Card

struct LensView: View {
    @ObservedObject var vm: LensViewModel
    var onClose: () -> Void
    var onDrag: () -> Void = {}
    var onPreview: (URL, String) -> Void = { _, _ in }
    @State private var appeared = false
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme

    static let radius: CGFloat = 16

    private var accent: EntityKind {
        vm.turns.first.flatMap { CardContent($0.markdown).kind } ?? .generic
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(vm.turns.enumerated()), id: \.element.id) { index, turn in
                        if let q = turn.question { question(q) }
                        if turn.markdown.trimmed.isEmpty && vm.isWorking && turn.id == vm.turns.last?.id {
                            LoadingSkeleton(status: vm.status, accent: accent.color, compact: index > 0)
                        } else if index == 0 {
                            CardMarkdown(content: CardContent(turn.markdown), accent: accent)
                        } else {
                            CardMarkdown(content: CardContent(turn.markdown), accent: accent, isFollowUp: true)
                        }
                    }
                    if let error = vm.error { errorBox(error) }
                }
                .padding(.horizontal, 18)
                .padding(.top, 4)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.easeOut(duration: 0.25), value: vm.turns.count)
                // A follow-up answer stays in view as it streams. The first answer is read from the top.
                .background(FollowScroll(active: vm.isWorking && vm.turns.count > 1, run: vm.turns.count))
            }
            .scrollIndicators(.never)
            if !vm.sources.isEmpty {
                sourcesRow
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            followUpField
        }
        .frame(minWidth: 320, minHeight: 240)
        .background { cardBackground }
        .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .overlay {
            // Hairline edge: a light rim on top, fading down, like machined glass.
            RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.22 : 0.85),
                                                      .white.opacity(scheme == .dark ? 0.06 : 0.25)],
                                             startPoint: .top, endPoint: .bottom), lineWidth: 1)
            RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                .strokeBorder(Color.black.opacity(scheme == .dark ? 0.5 : 0.10), lineWidth: 0.5)
        }
        .scaleEffect(appeared ? 1 : 0.96, anchor: .top)
        .opacity(appeared ? 1 : 0)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: appeared)
        .animation(.easeOut(duration: 0.3), value: vm.sources.isEmpty)
        .animation(.easeInOut(duration: 0.4), value: accent)
        .onAppear { appeared = true }
        .environment(\.openURL, OpenURLAction { url in
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .systemAction }
            onPreview(url, url.host ?? url.absoluteString)
            return .handled
        })
    }

    private var cardBackground: some View {
        ZStack(alignment: .topLeading) {
            GlassBackground()
            // A faint wash of the entity's colour from the top-left corner.
            RadialGradient(colors: [accent.color.opacity(scheme == .dark ? 0.30 : 0.16), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 320)
            LinearGradient(colors: [Color.white.opacity(scheme == .dark ? 0.03 : 0.35), .clear],
                           startPoint: .top, endPoint: .center)
        }
    }

    // MARK: Header (the drag handle)

    private var header: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().fill(accent.color.gradient).frame(width: 18, height: 18)
                Image(systemName: vm.isWorking && accent == .generic ? "sparkle.magnifyingglass" : accent.symbol)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
            }
            .shadow(color: accent.color.opacity(0.45), radius: 4, y: 1)
            Text(vm.contextSummary)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if vm.isWorking {
                ProgressView().controlSize(.mini).transition(.opacity)
            }
            HeaderButton(symbol: copied ? "checkmark" : "square.on.square", help: "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(vm.copyText, forType: .string)
                withAnimation(.easeOut(duration: 0.15)) { copied = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { withAnimation { copied = false } }
            }
            HeaderButton(symbol: "xmark", help: "Close (Esc)", action: onClose)
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.top, 11)
        .padding(.bottom, 9)
        .background(WindowDragArea(onDrag: onDrag))
        .help("Drag to move")
        .animation(.easeOut(duration: 0.2), value: vm.isWorking)
    }

    private func question(_ q: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(accent.color)
            Text(q)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
        .padding(.top, 4)
    }

    private func errorBox(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.system(size: 12.5)).foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.5))
    }

    // MARK: Sources

    private var sourcesRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Hairline()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Text("SOURCES")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(.tertiary)
                        .padding(.trailing, 2)
                    ForEach(vm.sources) { s in
                        if let url = URL(string: s.url) {
                            Link(destination: url) {
                                HStack(spacing: 5) {
                                    Text(String(s.domain.prefix(1)).uppercased())
                                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                                        .foregroundStyle(.white)
                                        .frame(width: 14, height: 14)
                                        .background(Circle().fill(SourceTint.color(for: s.domain).gradient))
                                    Text(s.domain)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.primary.opacity(0.8))
                                }
                                .padding(.leading, 4)
                                .padding(.trailing, 9)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.primary.opacity(0.055)))
                                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)
                            .overlay(HoverArea(delay: AppSettings.shared.hoverDelay) {
                                if AppSettings.shared.hoverPreviews { onPreview(url, s.title) }
                            })
                            .help(s.title)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 4)
            }
        }
        .padding(.bottom, 4)
    }

    // MARK: Follow-up

    private var followUpField: some View {
        FollowUpBar(vm: vm, voice: vm.voice, accent: accent.color)
    }
}

/// Type a follow-up, or click the mic and say it: the question is asked when you stop talking
/// (or click the mic again). Esc cancels listening.
private struct FollowUpBar: View {
    @ObservedObject var vm: LensViewModel
    @ObservedObject var voice: VoiceFollowUp
    let accent: Color
    @State private var followUp = ""
    @Environment(\.colorScheme) private var scheme

    private var listening: Bool { voice.phase == .listening }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: listening ? "waveform" : "sparkle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accent)
                .symbolEffect(.variableColor.iterative, isActive: listening)
            content
            if !voice.isBusy {
                Image(systemName: "return")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .opacity(followUp.isEmpty ? 0 : 1)
            }
            micButton
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(listening ? accent.opacity(scheme == .dark ? 0.16 : 0.09)
                            : Color.primary.opacity(scheme == .dark ? 0.08 : 0.045)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(listening ? accent.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: listening ? 1 : 0.5))
        .animation(.easeOut(duration: 0.2), value: voice.phase)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    @ViewBuilder private var content: some View {
        switch voice.phase {
        case .idle:
            if let note = voice.note {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("Ask a follow-up…", text: $followUp)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .disabled(vm.isWorking)
                    .onSubmit {
                        vm.ask(followUp)
                        followUp = ""
                    }
            }
        case .preparing(let status):
            Text(status)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .listening, .finishing:
            Text(voice.transcript.isEmpty ? "Listening… ask away" : voice.transcript)
                .font(.system(size: 12.5))
                .foregroundStyle(voice.transcript.isEmpty ? .secondary : .primary)
                .lineLimit(3)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(nil, value: voice.transcript)
        }
    }

    private var micButton: some View {
        Button { voice.toggle() } label: {
            ZStack {
                Circle()
                    .fill(listening ? accent : Color.primary.opacity(0.06))
                    .frame(width: 24, height: 24)
                if listening {
                    Circle()
                        .stroke(accent.opacity(0.5), lineWidth: 2)
                        .frame(width: 24, height: 24)
                        .scaleEffect(1 + CGFloat(voice.level) * 0.45)
                        .animation(.easeOut(duration: 0.1), value: voice.level)
                }
                if case .preparing = voice.phase {
                    ProgressView().controlSize(.mini)
                } else if voice.phase == .finishing {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: listening ? "stop.fill" : "mic.fill")
                        .font(.system(size: listening ? 9 : 11, weight: .semibold))
                        .foregroundStyle(listening ? Color.white : Color.secondary)
                }
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(vm.isWorking && !voice.isBusy)
        .help(listening ? "Stop and ask (Esc cancels)" : "Ask a follow-up by voice")
    }
}

private struct HeaderButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.primary.opacity(0.06)))
                .contentShape(Circle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct Hairline: View {
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
    }
}

/// A steady colour per site, so the same source always looks the same.
enum SourceTint {
    private static let palette: [Color] = [
        Color(red: 0.31, green: 0.45, blue: 0.98), Color(red: 0.05, green: 0.62, blue: 0.70),
        Color(red: 0.62, green: 0.36, blue: 0.95), Color(red: 0.96, green: 0.50, blue: 0.16),
        Color(red: 0.13, green: 0.66, blue: 0.43), Color(red: 0.90, green: 0.30, blue: 0.48),
    ]
    static func color(for domain: String) -> Color {
        let h = domain.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[h % palette.count]
    }
}

// MARK: - Loading

/// Shimmering placeholder lines in the card's shape while it's being written.
struct LoadingSkeleton: View {
    var status: String
    var accent: Color
    var compact = false
    @State private var phase: CGFloat = -1

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !compact {
                bar(width: 170, height: 18)
                bar(width: 120, height: 10).padding(.bottom, 4)
            }
            bar(width: nil, height: 10)
            bar(width: nil, height: 10)
            bar(width: 210, height: 10).padding(.bottom, compact ? 0 : 6)
            if !compact {
                ForEach(0..<3, id: \.self) { i in
                    HStack(spacing: 12) {
                        bar(width: 64, height: 9)
                        bar(width: [180, 140, 200][i], height: 9)
                    }
                }
            }
            HStack(spacing: 6) {
                Circle().fill(accent).frame(width: 5, height: 5)
                    .opacity(phase > 0 ? 1 : 0.35)
                Text(status.isEmpty ? "Working…" : status)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.2), value: status)
            }
            .padding(.top, 4)
        }
        .onAppear {
            withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) { phase = 1 }
        }
    }

    private func bar(width: CGFloat?, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(Color.primary.opacity(0.07))
            .overlay {
                GeometryReader { g in
                    LinearGradient(colors: [.clear, Color.primary.opacity(0.08), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: g.size.width * 0.6)
                        .offset(x: phase * g.size.width * 1.2)
                }
                .clipShape(RoundedRectangle(cornerRadius: height / 2, style: .continuous))
            }
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }
}

// MARK: - Markdown

/// Renders a card: title and kind pill, summary, facts as label/value rows, and a context callout.
/// Line-based, so partial (streaming) text renders as it arrives.
struct CardMarkdown: View {
    let content: CardContent
    let accent: EntityKind
    var isFollowUp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title = content.title {
                Text(title)
                    .font(.system(size: 21, weight: .bold))
                    .tracking(-0.3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                    .transition(.opacity)
            }
            if let kind = content.kind {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if !kind.label.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: kind.symbol).font(.system(size: 8.5, weight: .bold))
                            Text(kind.label.uppercased())
                                .font(.system(size: 9.5, weight: .bold))
                                .tracking(0.6)
                        }
                        .foregroundStyle(kind.color)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(kind.color.opacity(0.14)))
                        .overlay(Capsule().strokeBorder(kind.color.opacity(0.25), lineWidth: 0.5))
                        .fixedSize()
                    }
                    if let identity = content.identity {
                        inline(identity)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 6)
                .transition(.opacity)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { i, block in
                    view(for: block, previous: i > 0 ? blocks[i - 1] : nil)
                        .transition(.opacity.combined(with: .offset(y: 3)))
                }
            }
            .padding(.top, content.title == nil ? 0 : 10)
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.22), value: blocks.count)
    }

    enum Block: Equatable {
        case heading(String)
        case paragraph(String)
        case fact(label: String, value: String)
        case bullet(String)
        case context(String)
        case note(String)
    }

    private var blocks: [Block] {
        content.body.compactMap { raw in
            let l = raw.trimmed
            if l.isEmpty || l == "---" { return nil }
            if l.hasPrefix("#") { return .heading(l.drop(while: { $0 == "#" }).trimmed) }
            if l.hasPrefix("- ") || l.hasPrefix("* ") || l.hasPrefix("• ") {
                let item = String(l.dropFirst(2)).trimmed
                if let (label, value) = Self.labelled(item) { return .fact(label: label, value: value) }
                return .bullet(item)
            }
            if let (label, value) = Self.labelled(l), label.lowercased().hasPrefix("in this context") {
                return .context(value)
            }
            if l.hasPrefix("_") && l.hasSuffix("_") && l.count > 2 { return .note(String(l.dropFirst().dropLast())) }
            return .paragraph(l)
        }
    }

    /// `**Label:** value` → (Label, value).
    static func labelled(_ s: String) -> (String, String)? {
        guard s.hasPrefix("**") else { return nil }
        let rest = s.dropFirst(2)
        guard let end = rest.range(of: "**") else { return nil }
        var label = String(rest[..<end.lowerBound]).trimmed
        var value = String(rest[end.upperBound...]).trimmed
        if label.hasSuffix(":") { label.removeLast() } else if value.hasPrefix(":") { value = String(value.dropFirst()).trimmed } else { return nil }
        guard !label.isEmpty, label.count <= 28 else { return nil }
        return (label, value)
    }

    @ViewBuilder
    private func view(for block: Block, previous: Block?) -> some View {
        switch block {
        case .heading(let t):
            Text(t.uppercased())
                .font(.system(size: 10, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
                .padding(.top, 12)
                .padding(.bottom, 4)
        case .paragraph(let t):
            inline(t)
                .font(.system(size: 13.5))
                .lineSpacing(2.5)
                .foregroundStyle(.primary.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 10)
        case .fact(let label, let value):
            VStack(spacing: 0) {
                if case .fact = previous {} else { Hairline().padding(.bottom, 0) }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(label.uppercased())
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.5)
                        // Never break inside a word ("HEADQUARTER-S"): shrink a long one instead.
                        .lineLimit(label.split(separator: " ").count)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(.secondary)
                        .frame(width: 84, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    inline(value)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 7)
                Hairline()
            }
        case .bullet(let t):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(accent.color.opacity(0.8)).frame(width: 4.5, height: 4.5)
                    .alignmentGuide(.firstTextBaseline) { d in d[.bottom] + 1 }
                inline(t)
                    .font(.system(size: 13))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 3)
        case .context(let t):
            HStack(alignment: .top, spacing: 0) {
                RoundedRectangle(cornerRadius: 1.5).fill(accent.color.gradient).frame(width: 3)
                VStack(alignment: .leading, spacing: 3) {
                    Text("IN THIS CONTEXT")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(accent.color)
                    inline(t)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                Spacer(minLength: 0)
            }
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(accent.color.opacity(0.08)))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.top, 12)
        case .note(let t):
            inline(t)
                .font(.system(size: 12))
                .italic()
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
    }

    private func inline(_ s: String) -> Text {
        if let a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(a)
        }
        return Text(s)
    }
}
