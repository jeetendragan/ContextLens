import AppKit
import ScreenCaptureKit

/// Records demo videos and screenshots for the website (debug harness only).
/// Captures nothing but our own cards and the windows of one app, so the rest of the desktop never shows up.
@MainActor
final class DebugRecorder: NSObject {
    static let shared = DebugRecorder()
    private var stream: SCStream?
    /// SCStreamConfiguration doesn't retain its background color, so it has to outlive the capture.
    private let backdrop = CGColor(gray: 0.93, alpha: 1)

    private func filter(for rect: CGRect, bundle: String) async throws -> (SCContentFilter, CGRect)? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(rect.origin) }) else { return nil }
        let bundles = [bundle, Bundle.main.bundleIdentifier ?? ""]
        let apps = content.applications.filter { bundles.contains($0.bundleIdentifier) }
        let b = CGDisplayBounds(display.displayID)
        return (SCContentFilter(display: display, including: apps, exceptingWindows: []), rect.offsetBy(dx: -b.minX, dy: -b.minY))
    }

    private func configuration(_ source: CGRect) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.sourceRect = source
        c.width = Int(source.width * 2); c.height = Int(source.height * 2)
        c.showsCursor = false
        c.backgroundColor = backdrop
        return c
    }

    func shot(_ rect: CGRect, bundle: String, to url: URL) async throws {
        guard let (f, r) = try await filter(for: rect, bundle: bundle) else { return }
        let img = try await SCScreenshotManager.captureImage(contentFilter: f, configuration: configuration(r))
        try NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url)
    }

    @available(macOS 15.0, *)
    func start(_ rect: CGRect, bundle: String, to url: URL) async throws {
        guard stream == nil, let (f, r) = try await filter(for: rect, bundle: bundle) else { return }
        try? FileManager.default.removeItem(at: url)
        let c = configuration(r)
        c.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        let s = SCStream(filter: f, configuration: c, delegate: nil)
        let out = SCRecordingOutputConfiguration()
        out.outputURL = url
        out.outputFileType = .mp4
        out.videoCodecType = .h264
        try s.addRecordingOutput(SCRecordingOutput(configuration: out, delegate: self))
        try await s.startCapture()
        stream = s
    }

    func stop() async throws {
        guard let s = stream else { return }
        stream = nil
        try await s.stopCapture()
        try? await Task.sleep(for: .seconds(1))   // let the file be finalized
    }
}

@available(macOS 15.0, *)
extension DebugRecorder: SCRecordingOutputDelegate {
    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        lensLog.error("recording failed: \(error.localizedDescription, privacy: .public)")
    }
}
