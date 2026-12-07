import AppKit
import ScreenCaptureKit
import Vision

/// Reads the words on screen with Vision, for apps whose accessibility text has no positions
/// (Chrome answers every bounds query with an empty rect). Needs Screen Recording.
struct ScreenOCR: @unchecked Sendable {
    struct Line {
        let text: String
        let candidate: VNRecognizedText
    }
    let lines: [Line]
    /// The captured screen area (top-left coordinates), which Vision's normalized boxes map onto.
    let area: CGRect

    /// Captures `rect` (top-left screen coordinates, leaving our own windows out) and reads its text.
    static func read(_ rect: CGRect) async -> ScreenOCR? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mid = CGPoint(x: rect.midX, y: rect.midY)
            guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(mid) })
                    ?? content.displays.first else { return nil }
            let bounds = CGDisplayBounds(display.displayID)
            let area = rect.intersection(bounds)
            guard !area.isNull, area.width > 20, area.height > 20 else { return nil }

            let myPID = ProcessInfo.processInfo.processIdentifier
            let mine = content.applications.filter { $0.processID == myPID }
            let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
            let scale = CGFloat(filter.pointPixelScale)
            let config = SCStreamConfiguration()
            config.sourceRect = area.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            config.width = Int(area.width * scale)
            config.height = Int(area.height * scale)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let lines = (request.results ?? []).compactMap { obs -> Line? in
                guard let c = obs.topCandidates(1).first else { return nil }
                return Line(text: c.string, candidate: c)
            }
            return ScreenOCR(lines: lines, area: area)
        } catch {
            lensLog.error("ocr failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Screen rects (top-left coordinates) of `term`: on one line, or wrapped over two.
    func locate(_ term: String, avoiding taken: [CGRect] = []) -> [CGRect]? {
        let free: ([CGRect]) -> Bool = { rs in !rs.contains { r in taken.contains { $0.intersects(r) } } }
        for line in lines {
            for r in Self.wholeWordRanges(of: term, in: line.text) {
                if let box = rect(of: r, in: line), free([box]) { return [box] }
            }
        }
        // Wrapped: the first words end one line, the rest start the next.
        let words = term.split(separator: " ").map(String.init)
        guard words.count > 1 else { return nil }
        for (i, line) in lines.enumerated() where i + 1 < lines.count {
            for k in 1..<words.count {
                let head = words[..<k].joined(separator: " "), tail = words[k...].joined(separator: " ")
                let a = line.text, b = lines[i + 1].text
                guard a.trimmingCharacters(in: .whitespaces).lowercased().hasSuffix(head.lowercased()),
                      b.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix(tail.lowercased()),
                      let ra = a.range(of: head, options: [.caseInsensitive, .backwards]),
                      let rb = b.range(of: tail, options: .caseInsensitive),
                      let boxA = rect(of: ra, in: line),
                      let boxB = rect(of: rb, in: lines[i + 1]), free([boxA, boxB]) else { continue }
                return [boxA, boxB]
            }
        }
        return nil
    }

    /// Vision boxes whole tokens ("Bezos," with its comma), so measure the whitespace-delimited
    /// span and trim the punctuation around the term off its edges.
    private func rect(of range: Range<String.Index>, in line: Line) -> CGRect? {
        let text = line.candidate.string
        var lo = range.lowerBound, hi = range.upperBound
        while lo > text.startIndex, !text[text.index(before: lo)].isWhitespace { lo = text.index(before: lo) }
        while hi < text.endIndex, !text[hi].isWhitespace { hi = text.index(after: hi) }
        guard let obs = try? line.candidate.boundingBox(for: lo..<hi) else { return nil }
        let n = obs.boundingBox   // normalized, bottom-left origin
        var rect = CGRect(x: area.minX + n.minX * area.width,
                          y: area.minY + (1 - n.maxY) * area.height,
                          width: n.width * area.width, height: n.height * area.height)
        // Character widths: letters count 1, punctuation about half.
        func weight(_ s: Substring) -> CGFloat { s.reduce(0) { $0 + (($1.isLetter || $1.isNumber) ? 1 : 0.45) } }
        let total = weight(text[lo..<hi])
        if total > 0 {
            let per = rect.width / total
            let lead = weight(text[lo..<range.lowerBound]) * per, trail = weight(text[range.upperBound..<hi]) * per
            rect = CGRect(x: rect.minX + lead, y: rect.minY, width: rect.width - lead - trail, height: rect.height)
        }
        guard rect.width > 2, rect.height > 4, rect.height < 120 else { return nil }
        return rect
    }

    private static func wholeWordRanges(of term: String, in text: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var from = text.startIndex
        while let r = text.range(of: term, options: .caseInsensitive, range: from..<text.endIndex) {
            let before = r.lowerBound > text.startIndex ? text[text.index(before: r.lowerBound)] : " "
            let after = r.upperBound < text.endIndex ? text[r.upperBound] : " "
            if !before.isLetter && !before.isNumber && !after.isLetter && !after.isNumber { out.append(r) }
            from = r.upperBound
        }
        return out
    }
}
