import CoreImage
@testable import LightsmithKit
import XCTest

/// Spike (`docs/AUTO-PLAN.md`, skin ceiling): is direct sun falling on this face? Per face, on
/// the linear decode (true light ratios, before any stock), over the face models' skin on the
/// face only (not widened to necks, which are always in shadow):
///
/// - `ratio`: lit vs shadow side, stops (90th / 10th percentile of luminance).
/// - `edge`: how hard the light-to-shadow transition is: the 95th percentile of the
///   log-luminance gradient, in stops per face width, inside the skin (both neighbours skin).
/// - `blueShift`: how much bluer the shadow side is than the lit side (log2 B/R, darkest
///   quarter minus brightest quarter): sun leaves shadows to the blue sky.
/// - `vsScene`: lit side vs the frame's bright diffuse light (its 95th percentile), stops.
///
/// Writes a crop of every face to `build/auto-sheets/faces/` and `faces.json`, and a label
/// file for the owner (`tools/scene-light/faces.txt`, only if missing). Needs LIGHTSMITH_SAMPLES=1.
final class FaceLightProbeTests: XCTestCase {
    func testFaceLight() throws {
        let urls = AutoReference.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.") }
        let root = FilmPathProbeTests.repoRoot
        let out = root.appendingPathComponent("build/auto-sheets/faces", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let linearSpace = CGColorSpace(name: CGColorSpace.linearSRGB)!

        var rows: [[String: Any]] = []
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let sample = url.deletingPathExtension().lastPathComponent
            var s = EditSettings.unedited(source)
            s.noise = nil
            let scale = source.scale(forLongEdge: EditAnalysis.decodeLongEdge)
            // The masks' picture, as EditMasks decodes it.
            let shown = try EditRenderer.decode(source, settings: s, scale: scale)
            guard let cg = EditRenderer.context.createCGImage(shown, from: shown.extent, format: .RGBA8, colorSpace: SRGB.space),
                  let parts = try FaceParts.measure(cg), let skin = parts.mask(.skin) else { continue }
            let linear = try EditRenderer.decodeLinear(source, settings: s, scale: scale)
            let e = shown.extent.integral
            let w = Int(e.width), h = Int(e.height)
            var px = [Float](repeating: 0, count: w * h * 4)
            EditRenderer.context.render(linear.cropped(to: e), toBitmap: &px, rowBytes: w * 16, bounds: e, format: .RGBAf, colorSpace: linearSpace)
            var m = [Float](repeating: 0, count: w * h)
            EditRenderer.context.render(skin, toBitmap: &m, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
            func lum(_ i: Int) -> Float { max(0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2], 1e-5) }
            // The frame's bright diffuse light.
            var all = (0..<(w * h)).map { lum($0) }
            all.sort()
            let scene = all[Int(0.95 * Double(all.count))]

            // On Neutral, as the probe was fitted (new edits open on Classic since Dec 2).
            let opened = try EditRenderer.render(source, settings: EditSettings.neutralStart(source), scale: scale)
            for (index, face) in parts.faces.enumerated() {
                let b = face.bounds
                var ys: [(y: Float, blueRed: Float)] = []
                var grads: [Float] = []
                for y in max(1, Int(b.minY))..<min(h - 1, Int(b.maxY)) {
                    for x in max(1, Int(b.minX))..<min(w - 1, Int(b.maxX)) {
                        let i = y * w + x
                        guard m[i] > 0.5 else { continue }
                        let r = max(px[i * 4], 1e-5), bl = max(px[i * 4 + 2], 1e-5)
                        ys.append((lum(i), log2(bl / r)))
                        guard m[i - 1] > 0.5, m[i + 1] > 0.5, m[i - w] > 0.5, m[i + w] > 0.5 else { continue }
                        let gx = (log2(lum(i + 1)) - log2(lum(i - 1))) / 2, gy = (log2(lum(i + w)) - log2(lum(i - w))) / 2
                        grads.append((gx * gx + gy * gy).squareRoot() * Float(face.width))
                    }
                }
                guard ys.count > 100, grads.count > 50 else { continue }
                ys.sort { $0.y < $1.y }
                grads.sort()
                func p(_ q: Double) -> Float { ys[min(ys.count - 1, Int(q * Double(ys.count)))].y }
                let quarter = ys.count / 4
                let dark = ys.prefix(quarter).map(\.blueRed).reduce(0, +) / Float(quarter)
                let bright = ys.suffix(quarter).map(\.blueRed).reduce(0, +) / Float(quarter)
                let row: [String: Any] = [
                    "sample": sample, "face": index, "width": Int(face.width),
                    "x": Int(b.midX), "y": Int(b.midY),
                    "ratio": Double(log2(p(0.9) / p(0.1))),
                    "edge": Double(grads[Int(0.95 * Double(grads.count))]),
                    "blueShift": Double(dark - bright),
                    "vsScene": Double(log2(p(0.9) / scene)),
                ]
                rows.append(row)
                // A crop of the face as it opens, for labelling.
                let crop = CGRect(x: b.minX - b.width * 0.6, y: Double(h) - b.maxY - b.height * 0.6,
                                  width: b.width * 2.2, height: b.height * 2.2).intersection(opened.extent)
                if let c = EditRenderer.context.createCGImage(opened.cropped(to: crop), from: crop, format: .RGBA8, colorSpace: SRGB.space) {
                    try LocalFiles.jpegData(c)?.write(to: out.appendingPathComponent("\(sample)-\(index).jpg"))
                }
                print(String(format: "%@ face %d (w %3d at %4d,%4d): ratio %4.2f  edge %5.1f  blueShift %+5.2f  vsScene %+5.2f",
                             sample, index, Int(face.width), Int(b.midX), Int(b.midY), row["ratio"] as! Double,
                             row["edge"] as! Double, row["blueShift"] as! Double, row["vsScene"] as! Double))
            }
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
            .write(to: out.appendingPathComponent("faces.json"))

        // The owner's label file: one line per face, `sun N` to flip.
        let labels = root.appendingPathComponent("tools/scene-light/faces.txt")
        guard !FileManager.default.fileExists(atPath: labels.path) else { return }
        var text = """
        # Direct sun on each face: the answer key for the per-face spike (FaceLightProbeTests).
        # Each face's crop: build/auto-sheets/faces/<sample>-<face>.jpg (open build/auto-sheets/faces/index.html).
        # Flip N to Y where direct sun falls on the face (in vim, `r`). Leave N for shade, overcast,
        # soft directional light, after sunset, indoor. Delete a line for a face that isn't one.

        """
        var html = "<!doctype html><meta charset=utf-8><title>Faces</title><style>body{font:13px system-ui;background:#111;color:#ddd}figure{display:inline-block;margin:6px}img{height:160px;display:block}</style>"
        for r in rows {
            let name = "\(r["sample"]!)-\(r["face"]!)"
            text += "\(name)  sun N\n"
            html += "<figure><img src=\"\(name).jpg\"><figcaption>\(name)</figcaption></figure>"
        }
        try text.write(to: labels, atomically: true, encoding: .utf8)
        try html.write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
    }
}
