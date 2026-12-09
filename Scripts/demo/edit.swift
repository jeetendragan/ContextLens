// edit <in.mp4> <out.mp4> <start> <end> <cropX> <cropY> <cropW> <cropH> <outW> [patchX patchY patchW patchH patchFrom patchTo patchSrc]
// Trims, crops (top-left pixels) and compresses a demo. The optional patch covers an area (say, a key cap left on too long)
// between two times with what the video shows there at time patchSrc.
import AVFoundation
import CoreImage
let a = CommandLine.arguments, n = a.dropFirst(3).compactMap(Double.init)
let asset = AVURLAsset(url: URL(fileURLWithPath: a[1]))
let track = try await asset.loadTracks(withMediaType: .video)[0]
let size = try await track.load(.naturalSize)
func flip(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect { CGRect(x: x, y: size.height - y - h, width: w, height: h) }
let crop = flip(n[2], n[3], n[4], n[5]), scale = n[6] / n[4]
var patch: CIImage?
if n.count == 14 {
    let g = AVAssetImageGenerator(asset: asset); g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
    patch = CIImage(cgImage: try await g.image(at: CMTime(seconds: n[13], preferredTimescale: 600)).image).cropped(to: flip(n[7], n[8], n[9], n[10]))
}
let comp = try await AVMutableVideoComposition.videoComposition(with: asset) { r in
    var im = r.sourceImage
    let t = r.compositionTime.seconds
    if let patch, t >= n[11], t <= n[12] { im = patch.composited(over: im) }
    im = im.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    r.finish(with: im, context: nil)
}
comp.renderSize = CGSize(width: (n[6] / 2).rounded() * 2, height: (n[5] * scale / 2).rounded() * 2)
comp.frameDuration = CMTime(value: 1, timescale: 30)
let ex = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality)!
ex.videoComposition = comp
ex.timeRange = CMTimeRange(start: CMTime(seconds: n[0], preferredTimescale: 600), end: CMTime(seconds: n[1], preferredTimescale: 600))
ex.shouldOptimizeForNetworkUse = true
ex.fileLengthLimit = 2_500_000
try? FileManager.default.removeItem(atPath: a[2])
try await ex.export(to: URL(fileURLWithPath: a[2]), as: .mp4)
