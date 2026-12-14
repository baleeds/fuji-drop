import CoreImage
import ImageIO
@testable import LightsmithKit
import XCTest

/// LibRaw plan, step 2: a sheet for retuning the per-ISO starting noise values (`NoiseTuning`)
/// for our noise reduction and sharpening on the LibRaw decode.
///
/// One X-T1 frame per ISO (LIGHTSMITH_NOISE_RAFS, colon-separated, overrides), at the owner's
/// edit or else Auto's, decoded with LibRaw. Three 100 % patches per frame, found
/// automatically: a flat mid-tone, a flat shadow and the busiest mid-tone. For each patch,
/// three strips, each sweeping one control with the other two at today's starting values:
/// Noise Reduction, Color Noise, RAW Sharpening. Each strip starts with Apple's decode at
/// today's values, for reference. Patches are shown at 2×.
///
/// Writes PNGs and `index.html` to build/noise-sheets. Skipped without LIGHTSMITH_NOISE_SHEET.
final class NoiseSheetTests: XCTestCase {
    static let defaultFrames = [
        "samples/edits/DSCF1737.RAF",
        "samples/edits/DSCF0176.RAF",
        "samples/edits-excluded/DSCF2826.RAF",
        "samples/auto-export-2026-12-08/DSCF3626.RAF",
        "samples/auto-export-2026-12-08/DSCF3262.RAF",
    ]
    static let luminance = [0, 0.15, 0.3, 0.45, 0.6, 0.8]
    static let color = [0, 0.25, 0.5, 0.75, 1]
    static let sharpness = [0, 0.25, 0.5, 0.75, 1]
    let side = 220.0, zoom = 2.0

    func testNoiseSheet() throws {
        guard ProcessInfo.processInfo.environment["LIGHTSMITH_NOISE_SHEET"] != nil else {
            throw XCTSkip("Set LIGHTSMITH_NOISE_SHEET=1.")
        }
        let root = FilmPathProbeTests.repoRoot
        let paths = ProcessInfo.processInfo.environment["LIGHTSMITH_NOISE_RAFS"]?.split(separator: ":").map(String.init)
            ?? Self.defaultFrames
        let folder = root.appendingPathComponent("build/noise-sheets", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var html = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Noise starting values on LibRaw</title>
        <style>
        body { font: 14px -apple-system, sans-serif; background: #222; color: #ddd; margin: 24px; }
        h2 { margin-top: 48px; } h3 { margin: 24px 0 6px; color: #aaa; font-weight: 500; }
        .strip { display: flex; gap: 8px; overflow-x: auto; }
        figure { margin: 0; } figure img { display: block; image-rendering: pixelated; }
        figcaption { font-size: 12px; color: #aaa; padding: 3px 0 10px; }
        figcaption.now { color: #fc6; }
        .note { color: #999; max-width: 70em; }
        </style></head><body>
        <h1>Noise starting values on LibRaw</h1>
        <p class="note">One X-T1 frame per ISO, at the owner's edit (or Auto's), decoded with LibRaw. Each row sweeps one
        control with the others at today's starting values (<span style="color:#fc6">yellow</span>: today's value).
        The first tile is Apple's decode at today's values. Patches at 2× (100 % crops, doubled).
        For each ISO, pick a Noise Reduction, a Color Noise and a RAW Sharpening.</p>

        """
        for path in paths {
            let raw = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: raw.path) else { print("missing \(path)"); continue }
            try LibRawBacking.prepare(raw)
            let source = try EditRenderer.Source(url: raw)
            let tuned = try XCTUnwrap(source.tunedNoise)
            let (start, origin) = try startingEdit(source)
            let stem = raw.deletingPathExtension().lastPathComponent
            let iso = Int(source.iso ?? 0)
            print("\(stem): ISO \(iso), \(origin), today \(tuned)")

            func render(_ change: (inout EditSettings.Noise) -> Void, decoder: EditSettings.RAWDecoder? = nil) throws -> CIImage {
                var s = start
                var n = tuned
                change(&n)
                s.noise = n
                s.rawDecoder = decoder
                return try EditRenderer.render(source, settings: s)
            }
            let apple = try render({ _ in }, decoder: .apple)
            let patches = try findPatches(try render { _ in })

            html += "<h2>ISO \(iso) · \(stem) <span style=\"font-weight:400;color:#999\">(\(origin); today: Noise Reduction \(pct(tuned.luminance)), Color Noise \(pct(tuned.color)), RAW Sharpening \(pct(tuned.sharpness)))</span></h2>\n"
            let sweeps: [(String, [Double], WritableKeyPath<EditSettings.Noise, Double>)] = [
                ("Noise Reduction", Self.luminance, \.luminance),
                ("Color Noise", Self.color, \.color),
                ("RAW Sharpening", Self.sharpness, \.sharpness),
            ]
            var rendered: [String: [CIImage]] = [:]
            for (name, values, key) in sweeps {
                rendered[name] = try values.map { v in try render { $0[keyPath: key] = v } }
            }
            for (p, patch) in patches.enumerated() {
                html += "<h3>\(patch.label)</h3>\n"
                for (k, (name, values, key)) in sweeps.enumerated() {
                    html += "<div class=\"strip\">"
                    let file = "\(stem)-p\(p)-apple.png"
                    try write(apple, patch.rect, to: folder.appendingPathComponent(file))
                    html += figure(file, "Apple, today's", now: false)
                    for (i, v) in values.enumerated() {
                        let file = "\(stem)-p\(p)-s\(k)-\(i).png"
                        try write(rendered[name]![i], patch.rect, to: folder.appendingPathComponent(file))
                        html += figure(file, "\(name) \(pct(v))", now: abs(v - tuned[keyPath: key]) < 0.001)
                    }
                    html += "</div>\n"
                }
            }
        }
        html += "</body></html>\n"
        try html.write(to: folder.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print("SHEET \(folder.appendingPathComponent("index.html").path)")
    }

    private func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))" }

    private func figure(_ file: String, _ caption: String, now: Bool) -> String {
        "<figure><img src=\"\(file)\" width=\"\(Int(side * zoom))\"><figcaption\(now ? " class=\"now\"" : "")>\(caption)</figcaption></figure>"
    }

    /// The owner's edit if there's one beside the RAF, else Auto's on the opened photo.
    private func startingEdit(_ source: EditRenderer.Source) throws -> (EditSettings, String) {
        if let edit = AutoReference.edit(for: source.url) {
            return (EditSettings.opening(edit, on: source).0, "the owner's edit")
        }
        let opened = EditSettings.opening(nil, on: source).0
        return (try AutoAdjust.solve(source, settings: opened).values.applied(to: opened), "Auto")
    }

    struct Patch { let label: String; let rect: CGRect }

    /// A flat mid-tone, a flat shadow and the busiest mid-tone, by brightness and a box's
    /// mean gradient, on the render at 1/8 size.
    private func findPatches(_ image: CIImage) throws -> [Patch] {
        let e = image.extent, scale = 1.0 / 8
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(small.extent.width), h = Int(small.extent.height)
        var buf = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(small, toBitmap: &buf, rowBytes: w * 16,
                                    bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(w), height: CGFloat(h)),
                                    format: .RGBAf, colorSpace: SRGB.space)
        func luma(_ x: Int, _ y: Int) -> Float { let o = (y * w + x) * 4; return 0.2126 * buf[o] + 0.7152 * buf[o + 1] + 0.0722 * buf[o + 2] }
        let box = Int(side * scale)  // the patch at 1/8 size
        var cells: [(x: Int, y: Int, mean: Float, grad: Float)] = []
        for y in stride(from: box, to: h - 2 * box, by: box / 2) {
            for x in stride(from: box, to: w - 2 * box, by: box / 2) {
                var sum: Float = 0, g: Float = 0
                for j in 0..<box { for i in 0..<box {
                    let l = luma(x + i, y + j); sum += l
                    g += abs(l - luma(x + i + 1, y + j)) + abs(l - luma(x + i, y + j + 1))
                } }
                let n = Float(box * box)
                cells.append((x, y, sum / n, g / n))
            }
        }
        func rect(_ c: (x: Int, y: Int, mean: Float, grad: Float)) -> CGRect {
            // Bitmap rows run top down; the image's y runs up.
            CGRect(x: e.minX + CGFloat(c.x) / scale, y: e.maxY - CGFloat(c.y + box) / scale, width: side, height: side).integral
        }
        var out: [Patch] = []
        if let c = cells.filter({ $0.mean > 0.35 && $0.mean < 0.7 }).min(by: { $0.grad < $1.grad }) {
            out.append(Patch(label: "Flat mid-tone", rect: rect(c)))
        }
        if let c = cells.filter({ $0.mean > 0.08 && $0.mean < 0.25 }).min(by: { $0.grad < $1.grad }) {
            out.append(Patch(label: "Flat shadow", rect: rect(c)))
        }
        if let c = cells.filter({ $0.mean > 0.25 && $0.mean < 0.75 }).max(by: { $0.grad < $1.grad }) {
            out.append(Patch(label: "Busiest mid-tone", rect: rect(c)))
        }
        return out
    }

    private func write(_ image: CIImage, _ rect: CGRect, to url: URL) throws {
        let tile = image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY)).samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: zoom, y: zoom))
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(tile, from: tile.extent, format: .RGBA8, colorSpace: SRGB.space))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest), url.lastPathComponent)
    }
}
