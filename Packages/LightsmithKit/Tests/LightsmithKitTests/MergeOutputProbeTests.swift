import CoreImage
@testable import LightsmithKit
import ImageIO
import XCTest

/// Probe for merge output: storage format and colour. For every folder of RAFs under
/// `samples/bracket/` (a burst or bracket), merges it as the app does, then:
///
/// 1. **Storage.** Writes the merge as uncompressed half floats and as 16-bit integers with
///    lossless JPEG (`MergedImage.integers`) at 0, 1, 2 and 4 stops of headroom above the
///    reference's clip. Renders
///    each with `CIRAWFilter` at the same brightness (and +3 EV, to show the shadows) and
///    reports file size and how far each render is from the half-float one, in 8-bit levels.
/// 2. **Colour.** Renders the reference RAF as an unedited save does
///    (`RAWRenderer.renderImage`, the default stock) and compares, on block averages: the
///    merge's JPEG and DNG (`LinearOutput`), and a single-frame DNG save of the reference to
///    separate the decoder from the merge.
/// 3. **Noise.** High-pass noise of the reference frame vs the merge, on flat mid-tone tiles.
///
/// Writes `build/merge-probe/<group>/` (git-ignored): the files and small renders to look at.
/// Needs LIGHTSMITH_SAMPLES=1; skipped otherwise. Minutes per group.
final class MergeOutputProbeTests: XCTestCase {
    func testMergeOutputs() throws {
        guard ProcessInfo.processInfo.environment["LIGHTSMITH_SAMPLES"] == "1" else {
            throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 with RAF folders in samples/bracket/.")
        }
        let fm = FileManager.default
        // LIGHTSMITH_GROUPS: another folder of groups (relative to the repo), e.g. "samples".
        let groupsDir = FilmPathProbeTests.repoRoot.appendingPathComponent(
            ProcessInfo.processInfo.environment["LIGHTSMITH_GROUPS"] ?? "samples/bracket", isDirectory: true).resolvingSymlinksInPath()
        let only = ProcessInfo.processInfo.environment["LIGHTSMITH_ONLY"]
        guard fm.fileExists(atPath: groupsDir.path) else { throw XCTSkip("No samples/bracket/ folder.") }
        let groups = try fm.contentsOfDirectory(at: groupsDir, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .filter { only == nil || $0.lastPathComponent == only }
            .sorted { $0.path < $1.path }
        XCTAssertFalse(groups.isEmpty)
        for group in groups { try probe(group) }
    }

    private func probe(_ group: URL) throws {
        let fm = FileManager.default
        let name = group.lastPathComponent
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/merge-probe/\(name)", isDirectory: true)
        try? fm.removeItem(at: out)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let raws = try fm.contentsOfDirectory(at: group, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.uppercased() == "RAF" }.sorted { $0.path < $1.path }
        guard raws.count >= 2 else { return log(name, "skipped: fewer than 2 RAFs") }
        let exposures = raws.compactMap { Exposure(contentsOf: $0) }
        let reference = exposures.count == raws.count ? BracketFinder.referenceIndex(exposures) : 0
        let refRAF = raws[reference]
        let preview = try embeddedJPEG(refRAF, into: out)
        let cameraJPEG = try XCTUnwrap(ImageLoading.thumbnail(at: preview, maxPixelSize: 512))
        log(name, "\(raws.count) frames, reference \(refRAF.lastPathComponent); EV \(exposures.map { String(format: "%.2f", $0.ev) })")

        // Merge, keeping the reference's decode for the noise comparison.
        var frames = try raws.map { try XTransDecoder.decode($0) }
        let refFrame = frames[reference]
        let merged = try FrameMerger.merge(&frames, reference: reference)
        merged.report.forEach { log(name, "merge: \($0)") }
        log(name, String(format: "scale %.3f (peak = %.2f stops above the reference's clip), light %.2f",
                         merged.scale, log2(merged.scale), merged.averageLight))

        // 1. Storage.
        let half = out.appendingPathComponent("half.DNG")
        try DNGWriter.write(merged.image, to: half, baselineExposure: 0, preview: nil, compression: .none)
        let halfFilter = try XCTUnwrap(CIRAWFilter(imageURL: half))
        let baseEV = RAWRenderer.matchExposure(halfFilter, to: cameraJPEG, passes: 3, range: -4...8, draft: false)
        var halfRenders: [Float: [Float]] = [:]
        for push: Float in [0, 3] { halfRenders[push] = try render(half, exposure: baseEV + push) }
        log(name, String(format: "half floats, uncompressed: %@", megabytes(half)))
        for headroom in [0, 1, 2, 4] {
            let file = out.appendingPathComponent("int-h\(headroom).DNG")
            let image = try XCTUnwrap(merged.integers(headroom: headroom))
            let started = Date()
            try DNGWriter.write(image, to: file, baselineExposure: 0, preview: nil, compression: .losslessJPEG)
            let writeTime = Date().timeIntervalSince(started)
            // Integer white = 2^headroom × saturation; half-float white = scale × saturation.
            let shift = Float(headroom) - log2(merged.scale)
            var line = String(format: "int16 + lossless JPEG, %d stop(s) headroom: %@, write %.1f s, %.3f%% clipped",
                              headroom, megabytes(file), writeTime, clippedShare(merged, headroom: headroom) * 100)
            for push: Float in [0, 3] {
                let d = diff(try render(file, exposure: baseEV + push + shift), halfRenders[push]!)
                line += String(format: "; %+.0f EV: mean %.3f, p99.9 %.2f, max %.1f, darkest 10%% mean %.3f levels",
                               push, d.mean, d.p999, d.max, d.darkMean)
                if d.nonFinite > 0 { line += " (\(d.nonFinite) non-finite pixels skipped)" }
            }
            log(name, line)
        }
        halfRenders = [:]

        // 2. Colour. Everything against the reference RAF as an unedited save renders it.
        let size = 768
        let refRender = try RAWRenderer.renderImage(from: refRAF, longEdge: Double(size))
        try AutoSheetTests.write(refRender, to: out.appendingPathComponent("colour-raf-editor.jpg"))
        let stored = merged.stored()
        let mergeFiles = try LinearOutput.write(stored.image, stops: Double(log2(stored.white)), camera: cameraJPEG,
                                                metadataFrom: refRAF, name: "merge", into: out, compression: stored.compression)
        log(name, "merge output: \(mergeFiles.report)")
        let single = try DNGConverter.convert(raw: refRAF, preview: preview, name: "single", into: out)
        let candidates: [(String, CGImage)] = [
            ("single-frame DNG save, its JPEG", try XCTUnwrap(ImageLoading.thumbnail(at: single.jpeg, maxPixelSize: size))),
            ("single-frame DNG save, opened in the editor", try RAWRenderer.renderImage(from: single.dng, longEdge: Double(size))),
            ("merge, its JPEG as saved", try XCTUnwrap(ImageLoading.thumbnail(at: mergeFiles.jpeg, maxPixelSize: size))),
            ("merge DNG, opened in the editor", try RAWRenderer.renderImage(from: mergeFiles.dng, longEdge: Double(size))),
        ]
        for (i, (label, image)) in candidates.enumerated() {
            try AutoSheetTests.write(image, to: out.appendingPathComponent("colour-\(i + 1).jpg"))
            let c = compareColour(image, refRender)
            log(name, String(format: "colour vs RAF in editor: %@: brightness %+.2f EV, ΔE2000 mean %.1f p90 %.1f, chroma-only ΔE mean %.1f p90 %.1f",
                             label, c.ev, c.de, c.de90, c.chroma, c.chroma90))
        }

        // 3. Noise.
        if let n = noise(reference: refFrame, merged: merged) {
            log(name, String(format: "noise on %d flat tiles: merge/reference %.2f (expected 1/√light = %.2f)",
                             n.tiles, n.ratio, 1 / merged.averageLight.squareRoot()))
        }
    }

    // MARK: Storage helpers

    /// Share of samples `MergedImage.integers(headroom:)` clips: brighter than 2^headroom × the
    /// reference's saturation.
    private func clippedShare(_ merged: MergedImage, headroom: Int) -> Double {
        guard case .half(let px) = merged.image.samples else { return 0 }
        let limit = Float(1 << headroom) / merged.scale
        return Double(px.lazy.filter { Float($0) > limit }.count) / Double(px.count)
    }

    /// Full-size render as `CIRAWFilter` decodes it, sRGB-encoded floats (RGBA).
    private func render(_ dng: URL, exposure: Float) throws -> [Float] {
        let f = try XCTUnwrap(CIRAWFilter(imageURL: dng))
        f.exposure = exposure
        f.shadowBias = 0 // as the editor (`EditRenderer.rawFilter`); Core Image's default 5 cuts more from data stored lower
        let image = try XCTUnwrap(f.outputImage)
        return EditRenderer.rgbaFloats(image, bounds: image.extent, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    /// Differences in 8-bit levels, over RGB; "dark" is the darkest 10 % of `b` by green.
    private func diff(_ a: [Float], _ b: [Float]) -> (mean: Double, p999: Double, max: Double, darkMean: Double, nonFinite: Int) {
        precondition(a.count == b.count)
        let n = a.count / 4
        var hist = [Int](repeating: 0, count: 2561) // 0.1-level bins up to 256
        var sum = 0.0, maxD = 0.0
        var greens = [Float](); greens.reserveCapacity(n / 16)
        for i in stride(from: 0, to: n, by: 16) where b[i * 4 + 1].isFinite { greens.append(b[i * 4 + 1]) }
        greens.sort()
        let darkCut = greens[greens.count / 10]
        var darkSum = 0.0, darkCount = 0, nonFinite = 0, counted = 0
        for i in 0..<n {
            guard (0..<3).allSatisfy({ a[i * 4 + $0].isFinite && b[i * 4 + $0].isFinite }) else { nonFinite += 1; continue }
            counted += 1
            var px = 0.0
            for c in 0..<3 {
                let d = Double(abs(a[i * 4 + c] - b[i * 4 + c])) * 255
                sum += d; maxD = max(maxD, d)
                hist[min(Int(d * 10), 2560)] += 1
                px += d
            }
            if b[i * 4 + 1] <= darkCut { darkSum += px; darkCount += 3 }
        }
        let total = counted * 3
        var acc = 0, p999 = 0.0
        for (bin, count) in hist.enumerated() {
            acc += count
            if Double(acc) >= Double(total) * 0.999 { p999 = Double(bin) / 10; break }
        }
        return (sum / Double(total), p999, maxD, darkCount > 0 ? darkSum / Double(darkCount) : 0, nonFinite)
    }

    private func megabytes(_ url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return String(format: "%.1f MB", Double(size) / 1_000_000)
    }

    // MARK: Colour helpers

    /// Block averages (24 × 16 grid, both drawn to the same size): brightness gap from median
    /// luminance, ΔE2000, and ΔE2000 with lightness matched (colour alone).
    private func compareColour(_ image: CGImage, _ reference: CGImage)
        -> (ev: Double, de: Double, de90: Double, chroma: Double, chroma90: Double) {
        let gw = 24, gh = 16
        let a = blocks(image, gw, gh), b = blocks(reference, gw, gh)
        let ya = a.map(ColourMaths.luminance).sorted(), yb = b.map(ColourMaths.luminance).sorted()
        let ev = log2(max(ya[ya.count / 2], 1e-4) / max(yb[yb.count / 2], 1e-4))
        var de: [Double] = [], chroma: [Double] = []
        for i in a.indices {
            de.append(ColourMaths.deltaE2000(a[i], b[i]))
            // Same block with its lightness set to the reference's: scale linear RGB.
            let la = ColourMaths.linear(a[i]), lb = ColourMaths.luminance(b[i]), lya = ColourMaths.luminance(a[i])
            let k = lya > 1e-5 ? lb / lya : 1
            let scaled = SIMD3<Float>((0..<3).map { Float(SRGB.encode(min(la[$0] * k, 1))) })
            chroma.append(ColourMaths.deltaE2000(scaled, b[i]))
        }
        func p90(_ v: [Double]) -> Double { v.sorted()[v.count * 9 / 10] }
        func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(v.count) }
        return (ev, mean(de), p90(de), mean(chroma), p90(chroma))
    }

    private func blocks(_ image: CGImage, _ gw: Int, _ gh: Int) -> [SIMD3<Float>] {
        let w = gw * 16, h = gh * 16
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: SRGB.space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var out: [SIMD3<Float>] = []
        for by in 0..<gh {
            for bx in 0..<gw {
                // Average in linear light, back to sRGB.
                var s = SIMD3<Double>(0, 0, 0)
                for y in by * 16..<(by + 1) * 16 {
                    for x in bx * 16..<(bx + 1) * 16 {
                        let i = (y * w + x) * 4
                        s += ColourMaths.linear(SIMD3(Float(px[i]) / 255, Float(px[i + 1]) / 255, Float(px[i + 2]) / 255))
                    }
                }
                s /= 256
                out.append(SIMD3((0..<3).map { Float(SRGB.encode(s[$0])) }))
            }
        }
        return out
    }

    private func embeddedJPEG(_ raw: URL, into out: URL) throws -> URL {
        let url = out.appendingPathComponent("camera.jpg")
        try RAWContainers.embeddedJPEG(in: raw).write(to: url)
        return url
    }

    // MARK: Noise

    /// Green-channel high-pass noise (pixel minus its 3×3 mean), relative to the tile's mean, on
    /// 64 px tiles that are mid-tone and flat (least structure in their 8 px block means, judged
    /// on the merge). Same tiles in both; the merge is aligned to the reference.
    private func noise(reference ref: XTransImage, merged: MergedImage) -> (ratio: Double, tiles: Int)? {
        guard case .half(let m) = merged.image.samples else { return nil }
        let w = ref.width, h = ref.height, t = 64
        let c = merged.image.crop
        let refSat = Float(ref.pixels.max() ?? 65535)
        func refG(_ x: Int, _ y: Int) -> Float { Float(ref.pixels[(y * w + x) * 3 + 1]) / refSat }
        func mG(_ x: Int, _ y: Int) -> Float { Float(m[(y * w + x) * 3 + 1]) }
        struct Tile { var x: Int; var y: Int; var structure: Double }
        var tiles: [Tile] = []
        for ty in stride(from: c.y + 8, to: c.y + c.height - t - 8, by: t) {
            for tx in stride(from: c.x + 8, to: c.x + c.width - t - 8, by: t) {
                var means: [Double] = []
                for by in stride(from: 0, to: t, by: 8) {
                    for bx in stride(from: 0, to: t, by: 8) {
                        var s: Float = 0
                        for y in 0..<8 { for x in 0..<8 { s += mG(tx + bx + x, ty + by + y) } }
                        means.append(Double(s / 64))
                    }
                }
                let mean = means.reduce(0, +) / Double(means.count)
                let refMean = (0..<t).reduce(Float(0)) { a, y in a + (0..<t).reduce(Float(0)) { $0 + refG(tx + $1, ty + y) } } / Float(t * t)
                guard refMean > 0.03, refMean < 0.5, mean > 0 else { continue }
                let sd = (means.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(means.count)).squareRoot()
                tiles.append(Tile(x: tx, y: ty, structure: sd / mean))
            }
        }
        guard tiles.count >= 20 else { return nil }
        let flat = tiles.sorted { $0.structure < $1.structure }.prefix(max(20, tiles.count / 20))
        func relativeNoise(_ g: (Int, Int) -> Float, _ tile: Tile) -> Double {
            var sum = 0.0, sq = 0.0, mean = 0.0
            var n = 0
            for y in tile.y..<tile.y + t {
                for x in tile.x..<tile.x + t {
                    var s: Float = 0
                    for dy in -1...1 { for dx in -1...1 { s += g(x + dx, y + dy) } }
                    let d = Double(g(x, y) - s / 9)
                    sum += d; sq += d * d; mean += Double(g(x, y)); n += 1
                }
            }
            let sd = (sq / Double(n) - (sum / Double(n)) * (sum / Double(n))).squareRoot()
            return sd / (mean / Double(n))
        }
        let ratios = flat.map { relativeNoise(mG, $0) / relativeNoise(refG, $0) }.sorted()
        return (ratios[ratios.count / 2], flat.count)
    }

    private func log(_ group: String, _ line: String) { print("MergeProbe [\(group)] \(line)") }
}
