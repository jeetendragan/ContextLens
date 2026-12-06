// Renders the Context Lens app icon and writes Resources/AppIcon.icns.
// Usage: swift Scripts/make-icon.swift   (run from the repo root)
import AppKit
import CoreGraphics

func render(_ size: Int) -> CGImage {
    let s = CGFloat(size)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1024, y: s / 1024)          // draw in a 1024 grid

    func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: cs, components: [r / 255, g / 255, b / 255, a])!
    }

    // macOS icon grid: 824×824 rounded square centred in 1024, corner ≈ 185.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Soft drop shadow under the tile.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 34, color: rgb(60, 20, 10, 0.35))
    ctx.addPath(tilePath); ctx.setFillColor(rgb(255, 140, 90)); ctx.fillPath()
    ctx.restoreGState()

    // Warm sunset gradient: peach at the top, coral, then a soft magenta at the bottom.
    ctx.saveGState()
    ctx.addPath(tilePath); ctx.clip()
    let bg = CGGradient(colorsSpace: cs, colors: [rgb(255, 204, 112), rgb(255, 128, 96), rgb(235, 82, 128)] as CFArray,
                        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // Gentle top highlight.
    let hl = CGGradient(colorsSpace: cs, colors: [rgb(255, 255, 255, 0.28), rgb(255, 255, 255, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(hl, startCenter: CGPoint(x: 400, y: 860), startRadius: 0,
                           endCenter: CGPoint(x: 400, y: 860), endRadius: 520, options: [])
    ctx.restoreGState()

    // The lens: a chunky white ring with a rounded handle, slightly tilted.
    let center = CGPoint(x: 462, y: 566)
    let ringR: CGFloat = 228, ringW: CGFloat = 64

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: rgb(120, 30, 40, 0.30))
    // Handle.
    ctx.setLineCap(.round)
    ctx.setLineWidth(92)
    ctx.setStrokeColor(rgb(255, 255, 255))
    let angle: CGFloat = -.pi / 4
    let hStart = CGPoint(x: center.x + cos(angle) * (ringR + ringW / 2 - 8), y: center.y + sin(angle) * (ringR + ringW / 2 - 8))
    let hEnd = CGPoint(x: center.x + cos(angle) * (ringR + 210), y: center.y + sin(angle) * (ringR + 210))
    ctx.move(to: hStart); ctx.addLine(to: hEnd); ctx.strokePath()
    // Ring.
    ctx.setLineWidth(ringW)
    ctx.addEllipse(in: CGRect(x: center.x - ringR, y: center.y - ringR, width: 2 * ringR, height: 2 * ringR))
    ctx.strokePath()
    ctx.restoreGState()

    // Glass: a soft light-cream fill inside the ring.
    let glassR = ringR - ringW / 2
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - glassR, y: center.y - glassR, width: 2 * glassR, height: 2 * glassR))
    ctx.clip()
    let glass = CGGradient(colorsSpace: cs, colors: [rgb(255, 250, 240, 0.95), rgb(255, 228, 200, 0.85)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(glass, start: CGPoint(x: center.x, y: center.y + glassR), end: CGPoint(x: center.x, y: center.y - glassR), options: [])
    ctx.restoreGState()

    // A friendly sparkle inside the lens (four-point star) plus a tiny companion.
    func sparkle(at c: CGPoint, r: CGFloat, color: CGColor) {
        let p = CGMutablePath()
        let inner = r * 0.28
        for i in 0..<8 {
            let a = CGFloat(i) * .pi / 4 + .pi / 2
            let rr = i % 2 == 0 ? r : inner
            let pt = CGPoint(x: c.x + cos(a) * rr, y: c.y + sin(a) * rr)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        ctx.addPath(p); ctx.setFillColor(color); ctx.fillPath()
    }
    let starColor = rgb(255, 120, 92)
    sparkle(at: CGPoint(x: center.x - 10, y: center.y + 6), r: 112, color: starColor)
    sparkle(at: CGPoint(x: center.x + 88, y: center.y + 92), r: 38, color: rgb(255, 170, 90))

    // Glass glint.
    ctx.saveGState()
    ctx.setStrokeColor(rgb(255, 255, 255, 0.9)); ctx.setLineWidth(18); ctx.setLineCap(.round)
    ctx.addArc(center: center, radius: glassR - 30, startAngle: .pi * 0.62, endAngle: .pi * 0.86, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

func png(_ img: CGImage) -> Data {
    NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let root = URL(fileURLWithPath: fm.currentDirectoryPath)
let iconset = root.appendingPathComponent("build.noindex/AppIcon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! png(render(base)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try! png(render(base * 2)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try! png(render(1024)).write(to: root.appendingPathComponent("Resources/AppIcon-preview.png"))

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", root.appendingPathComponent("Resources/AppIcon.icns").path]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
