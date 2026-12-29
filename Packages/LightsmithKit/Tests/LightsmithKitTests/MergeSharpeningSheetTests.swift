import CoreImage
@testable import LightsmithKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// A sheet for picking merges' starting RAW Sharpening (and the noise reduction under it).
///
/// For each group (LIGHTSMITH_MERGE_GROUPS, colon-separated folders of RAFs relative to the
/// repo; default the reds burst and the three brackets), merges as the app does and renders the
/// merge at variants of its starting noise values. Three 100 % patches per group, the busiest
/// in structure (4 px block means, so edges rather than noise), shown at 2×. Per patch, one
/// strip per sweep, each starting with the reference frame alone as our DNG at its own starting
/// values, for comparison:
/// - Sharpening amount, radius 0.8;
/// - Radius, amount 1.0;
/// - Noise Reduction, amount 1.0;
/// - Halo suppression, amount 1.25.
///
/// Writes PNGs and `index.html` to build/merge-sharpening. Skipped without LIGHTSMITH_MERGE_SHEET.
final class MergeSharpeningSheetTests: XCTestCase {
    static let defaultGroups = ["samples/merge-reds-work", "samples/bracket/glacier",
                                "samples/bracket/chapel-at-night", "samples/bracket/sign-with-kids"]

    struct Sweep {
        let title: String
        let variants: [(String, EditSettings.Noise)]
    }

    func sweeps(_ start: EditSettings.Noise) -> [Sweep] {
        func with(_ f: (inout EditSettings.Noise) -> Void) -> EditSettings.Noise { var n = start; f(&n); return n }
        return [
            Sweep(title: "Sharpening amount (radius 0.8)", variants: [0.5, 0.75, 1.0, 1.25, 1.5].map { a in
                (String(format: "%.2f%@", a, a == start.sharpness ? " (today)" : ""), with { $0.sharpness = a; $0.radius = 0.8 })
            }),
            Sweep(title: "Radius (amount 1.0)", variants: [0.6, 0.8, 1.0, 1.2, 1.5].map { r in
                (String(format: "%.1f", r), with { $0.sharpness = 1; $0.radius = r })
            }),
            Sweep(title: "Noise Reduction (amount 1.0)", variants: [0, 0.15, 0.3, 0.45].map { l in
                (String(format: "%.2f%@", l, abs(l - start.luminance) < 0.01 ? " (today)" : ""), with { $0.sharpness = 1; $0.luminance = l })
            }),
            Sweep(title: "Halo suppression (amount 1.25)", variants: [0, 0.5, 1].map { h in
                (String(format: "%.1f", h), with { $0.sharpness = 1.25; $0.halo = h })
            }),
        ]
    }

    let crop = 200, zoom = 2, gap = 8

    func testSheet() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_MERGE_SHEET"] != nil else { throw XCTSkip("Set LIGHTSMITH_MERGE_SHEET=1.") }
        let root = FilmPathProbeTests.repoRoot
        let groups = env["LIGHTSMITH_MERGE_GROUPS"]?.split(separator: ":").map(String.init) ?? Self.defaultGroups
        let folder = root.appendingPathComponent("build/merge-sharpening", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var html = """
        <!doctype html><meta charset="utf-8"><title>Merge sharpening</title>
        <style>body{font:14px -apple-system,sans-serif;background:#222;color:#ddd;margin:20px}
        h2{margin-top:40px}h3{margin:18px 0 4px;font-weight:500}img{display:block;image-rendering:pixelated}
        .labels{display:flex;gap:\(gap)px}.labels span{width:\(crop * zoom)px;color:#aaa}</style>
        <h1>Merge sharpening</h1>
        <p>Patches at 100 %, shown 2×. Each strip starts with the reference frame alone (our DNG at its own starting values).</p>

        """
        for group in groups {
            html += try sheet(for: root.appendingPathComponent(group, isDirectory: true), into: folder)
        }
        try html.write(to: folder.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print("Sheet: \(folder.path)/index.html")
    }

    private func sheet(for group: URL, into folder: URL) throws -> String {
        let name = group.lastPathComponent
        let work = folder.appendingPathComponent("work-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let raws = try FileManager.default.contentsOfDirectory(at: group, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.uppercased() == "RAF" }.sorted { $0.path < $1.path }
        let exposures = raws.compactMap { Exposure(contentsOf: $0) }
        let reference = exposures.count == raws.count ? BracketFinder.referenceIndex(exposures) : 0
        let refRAF = raws[reference]
        let previewURL = work.appendingPathComponent("camera.jpg")
        try RAWContainers.embeddedJPEG(in: refRAF).write(to: previewURL)
        let camera = try XCTUnwrap(ImageLoading.thumbnail(at: previewURL, maxPixelSize: 512))
        var frames = try raws.map { try XTransDecoder.decode($0) }
        let merged = try FrameMerger.merge(&frames, reference: reference)
        let stored = merged.stored()
        let dng = try LinearOutput.write(stored.image, stops: Double(log2(stored.white)), camera: camera,
                                         metadataFrom: refRAF, name: "merge", into: work, compression: stored.compression).dng
        let single = try DNGConverter.convert(raw: refRAF, preview: previewURL, name: "single", into: work).dng
        let source = try EditRenderer.Source(url: dng)
        let start = try XCTUnwrap(source.tunedNoise)
        let singleSource = try EditRenderer.Source(url: single)
        let singleNoise = try XCTUnwrap(singleSource.tunedNoise)
        print("Sheet \(name): merge \(source.tunedFor) \(start); single \(singleSource.tunedFor) \(singleNoise)")

        let singleImage = try render(singleSource, singleNoise)
        let todayImage = try render(source, start)
        let patches = busiest(todayImage, count: 3)
        let singlePixels = rgba(singleImage), todayPixels = rgba(todayImage)
        let offsets = patches.map { offset(singlePixels, singleImage.width, singleImage.height, todayPixels, todayImage.width, $0.x, $0.y) }

        var html = String(format: "<h2>%@</h2><p>%d frames, %.2f frames of light; merge starts from %@: noise reduction %.2f, colour %.2f, sharpening %.2f radius %.1f. Reference frame alone: %@, noise reduction %.2f, sharpening %.2f.</p>\n",
                          name, merged.framesUsed, merged.averageLight, source.tunedFor, start.luminance, start.color, start.sharpness,
                          start.radius, singleSource.tunedFor, singleNoise.luminance, singleNoise.sharpness)
        for (s, sweep) in sweeps(start).enumerated() {
            let images = try sweep.variants.map { try render(source, $0.1) }
            for (p, patch) in patches.enumerated() {
                let file = "\(name)-p\(p + 1)-s\(s + 1).png"
                let cells = [(singleImage, offsets[p])] + images.map { ($0, (0, 0)) }
                try strip(cells, x: patch.x, y: patch.y, to: folder.appendingPathComponent(file))
                if p == 0 { html += "<h3>\(sweep.title)</h3>" }
                html += "<div class=labels><span>reference frame alone</span>" + sweep.variants.map { "<span>\($0.0)</span>" }.joined() + "</div>"
                html += "<img src=\"\(file)\" alt=\"\(name) patch \(p + 1), \(sweep.title)\">\n"
            }
        }
        return html
    }

    private func render(_ source: EditRenderer.Source, _ noise: EditSettings.Noise) throws -> CGImage {
        var settings = EditSettings.unedited(source)
        settings.noise = noise
        let image = try EditRenderer.render(source, settings: settings, scale: 1)
        return try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    }

    private func strip(_ cells: [(CGImage, (Int, Int))], x: Int, y: Int, to url: URL) throws {
        let cell = crop * zoom
        let ctx = CGContext(data: nil, width: cell * cells.count + gap * (cells.count - 1), height: cell, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 0.13, green: 0.13, blue: 0.13, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: cell))
        ctx.interpolationQuality = .none
        for (j, (image, o)) in cells.enumerated() {
            let c = try XCTUnwrap(image.cropping(to: CGRect(x: x + o.0, y: y + o.1, width: crop, height: crop)))
            ctx.draw(c, in: CGRect(x: j * (cell + gap), y: 0, width: cell, height: cell))
        }
        let d = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(d, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(d))
    }

    /// Top-left corners of the `count` crops with the most structure, apart from each other.
    private func busiest(_ image: CGImage, count: Int) -> [(x: Int, y: Int)] {
        let px = rgba(image), w = image.width, h = image.height
        let b = 4, bw = w / b, bh = h / b
        var g = [Double](repeating: 0, count: bw * bh)
        for by in 0..<bh { for bx in 0..<bw {
            var s = 0.0
            for y in 0..<b { for x in 0..<b { s += Double(px[((by * b + y) * w + bx * b + x) * 4 + 1]) } }
            g[by * bw + bx] = s / Double(b * b)
        } }
        let tb = crop / b
        var tiles: [(x: Int, y: Int, e: Double)] = []
        // Clear of the edges by 120 px, where the reference frame's crop may not reach.
        for ty in stride(from: 120 / b, to: bh - tb - 120 / b, by: tb / 2) {
            for tx in stride(from: 120 / b, to: bw - tb - 120 / b, by: tb / 2) {
                var e = 0.0
                for y in ty..<ty + tb { for x in tx..<tx + tb {
                    let i = y * bw + x
                    e += abs(4 * g[i] - g[i - 1] - g[i + 1] - g[i - bw] - g[i + bw])
                } }
                tiles.append((tx * b, ty * b, e))
            }
        }
        var picked: [(x: Int, y: Int)] = []
        for t in tiles.sorted(by: { $0.e > $1.e }) where picked.count < count {
            if picked.allSatisfy({ abs($0.x - t.x) > w / 5 || abs($0.y - t.y) > h / 5 }) { picked.append((t.x, t.y)) }
        }
        return picked
    }

    /// Where the merge's crop at (cx, cy) sits in the reference frame's render (its geometry differs).
    private func offset(_ px: [UInt8], _ w: Int, _ h: Int, _ mpx: [UInt8], _ mw: Int, _ cx: Int, _ cy: Int) -> (Int, Int) {
        var best = (0, 0), bestD = Double.infinity
        for dy in -20...120 { for dx in -20...120 {
            guard cx + dx >= 0, cy + dy >= 0, cx + dx + crop <= w, cy + dy + crop <= h else { continue }
            var d = 0.0
            for y in stride(from: cy, to: cy + crop, by: 3) { for x in stride(from: cx, to: cx + crop, by: 3) {
                d += abs(Double(mpx[(y * mw + x) * 4 + 1]) - Double(px[((y + dy) * w + x + dx) * 4 + 1]))
            } }
            if d < bestD { bestD = d; best = (dx, dy) }
        } }
        return best
    }

    private func rgba(_ image: CGImage) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return px
    }
}
