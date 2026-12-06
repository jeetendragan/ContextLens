import AppKit
import ScreenCaptureKit

/// Small screenshot around the cursor, with a ring marking the pointer.
/// Helps where apps don't expose text (PDFs, canvas apps, images) and pinpoints the hovered word.
enum ScreenSnapshot {
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    /// `point` is in global screen coordinates with a top-left origin.
    static func capture(around point: CGPoint, size: CGSize = CGSize(width: 640, height: 320)) async -> Data? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(point) })
                    ?? content.displays.first else { return nil }

            let bounds = CGDisplayBounds(display.displayID)
            let wanted = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                width: size.width, height: size.height)
            let rect = wanted.intersection(bounds)
            guard !rect.isNull, rect.width > 20, rect.height > 20 else { return nil }
            let local = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)

            // Leave our own floating card out of the picture.
            let myPID = ProcessInfo.processInfo.processIdentifier
            let mine = content.applications.filter { $0.processID == myPID }
            let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])

            let scale = CGFloat(filter.pointPixelScale)
            let config = SCStreamConfiguration()
            config.sourceRect = local
            config.width = Int(local.width * scale)
            config.height = Int(local.height * scale)
            config.showsCursor = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let cursor = CGPoint(x: (point.x - rect.minX) * scale, y: (point.y - rect.minY) * scale)
            return annotate(image, cursorTopLeft: cursor, scale: scale)
        } catch {
            lensLog.error("screenshot failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func annotate(_ image: CGImage, cursorTopLeft c: CGPoint, scale: CGFloat) -> Data? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // CoreGraphics has a bottom-left origin.
        let center = CGPoint(x: c.x, y: CGFloat(h) - c.y)
        let r = 20 * scale
        ctx.setStrokeColor(CGColor(red: 1, green: 0.15, blue: 0.15, alpha: 0.9))
        ctx.setLineWidth(2 * scale)
        ctx.strokeEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))

        guard let out = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: out)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}
