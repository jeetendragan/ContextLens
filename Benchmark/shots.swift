// swift Benchmark/shots.swift: draws the screenshot each lookup case would have, into Benchmark/shots/<id>.jpg.
// Same size and red ring as the app's own screenshots (640×320 points at 2×).
import AppKit
let dir = URL(fileURLWithPath: "Benchmark")
let set = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("cases.json"))) as! [String: [[String: Any]]]
let W: CGFloat = 640, H: CGFloat = 320

for c in set["lookups"]! where c["rows"] == nil {   // the several-terms cases go without
    let id = c["id"] as! String, text = c["sentence"] as! String
    let word = (c["selection"] as? String) ?? (c["word"] as! String)
    let dark = id == "pic-terminal" || id == "pic-chat", mono = id == "pic-terminal"
    let font = mono ? NSFont.monospacedSystemFont(ofSize: 15, weight: .regular) : NSFont.systemFont(ofSize: 18)
    let para = NSMutableParagraphStyle(); para.lineSpacing = 8; para.paragraphSpacing = 6
    let at = NSMutableAttributedString(string: text, attributes: [.font: font, .paragraphStyle: para, .foregroundColor: dark ? NSColor.white : NSColor.black])
    let r = (text as NSString).range(of: word)
    precondition(r.length > 0, id)
    if c["selection"] != nil { at.addAttribute(.backgroundColor, value: NSColor(red: 0.7, green: 0.83, blue: 1, alpha: 1), range: r) }
    let store = NSTextStorage(attributedString: at), lm = NSLayoutManager(), box = NSTextContainer(size: NSSize(width: 520, height: 280))
    lm.addTextContainer(box); store.addLayoutManager(lm)
    let chart = id == "pic-chart", left: CGFloat = 60, top: CGFloat = 80
    let b = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil), in: box)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * 2), pixelsHigh: Int(H * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: W, height: H)
    let g = NSGraphicsContext(bitmapImageRep: rep)!
    let flip = NSGraphicsContext(cgContext: g.cgContext, flipped: true)
    NSGraphicsContext.current = flip
    g.cgContext.translateBy(x: 0, y: H); g.cgContext.scaleBy(x: 1, y: -1)
    (dark ? NSColor(white: 0.12, alpha: 1) : .white).setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
    var ring = CGPoint(x: left + b.midX, y: top + b.midY)
    if chart {
        for (i, l) in text.components(separatedBy: "\n").enumerated() {
            let p = l.components(separatedBy: " "), y = 60 + CGFloat(i) * 75
            NSAttributedString(string: p[0], attributes: [.font: font]).draw(at: NSPoint(x: 40, y: y + 10))
            NSColor.systemBlue.setFill(); NSRect(x: 150, y: y, width: CGFloat(Double(p[1])!) * 5, height: 44).fill()
            if p[0] == word { ring = CGPoint(x: 80, y: y + 21) }
        }
        NSAttributedString(string: "AI chip revenue, $B", attributes: [.font: NSFont.boldSystemFont(ofSize: 18)]).draw(at: NSPoint(x: 40, y: 18))
    } else {
        lm.drawBackground(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs), at: NSPoint(x: left, y: top))
        lm.drawGlyphs(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs), at: NSPoint(x: left, y: top))
    }
    NSColor(red: 1, green: 0.15, blue: 0.15, alpha: 0.9).setStroke()
    let o = NSBezierPath(ovalIn: NSRect(x: ring.x - 20, y: ring.y - 20, width: 40, height: 40)); o.lineWidth = 2; o.stroke()
    try rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])!.write(to: dir.appendingPathComponent("shots/\(id).jpg"))
}
