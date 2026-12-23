import CoreImage
import Foundation
import XCTest
@testable import LightsmithKit

/// Where the iPhone camera's own photos land (Dec 20): the same measurements on its finished
/// pictures, on Lightsmith's Auto of the samples and on the owner's edits, by the light Auto's
/// classifier reads. Not pairs of one scene: each set's spread, to check Auto's targets (skin on
/// the vectorscope, the faces' brightness, how neutral whites end, the picture's ends) against
/// Apple's. Measured as Auto measures (`Scene.skinHue`, `Scene.stats`): faces' skin at the trial
/// size, luma and Rec.709 CbCr of the sRGB picture.
///
/// iPhone photos (HEIC, JPEG) from LIGHTSMITH_IPHONE_DIR; Auto and the owner's edits with
/// LIGHTSMITH_SAMPLES=1 (either alone works). Writes `build/auto-data/apple-look.json`:
///
///     LIGHTSMITH_IPHONE_DIR=~/Pictures/iphone-sample tools/auto-tests.sh AppleLookProbeTests
final class AppleLookProbeTests: XCTestCase {
    /// One picture's measurements; nil fields where it has no measurable skin or whites.
    struct Look: Codable {
        var set: String, name: String
        var light: String, classes: [String: Double]
        var faces = 0
        var skinEdge: Double?, skinMedian: Double?, skinChroma: Double?
        /// The lightest face's skin, 95th percentile luma (Auto's skin cap is on this).
        var faceLuma: Double?
        /// Bright near-neutral pixels (luma 60–97, L*a*b* chroma under 12): mean a*, b*, and
        /// their share of the frame.
        var whiteA: Double?, whiteB: Double?, whiteShare = 0.0
        /// Luma percentiles of the whole frame: 1st, 5th, 50th, 95th, 99th.
        var luma: [Double] = []
    }

    static let pictureLongEdge = EditAnalysis.decodeLongEdge

    /// Measures `cg` (sRGB, at `pictureLongEdge`).
    static func look(_ cg: CGImage, set: String, name: String) throws -> Look {
        let classes = SceneClassifier.classify(cg)
        let light = AutoAdjust.SceneClass.lights.max { (classes[$0] ?? 0) < (classes[$1] ?? 0) }
        var look = Look(set: set, name: name, light: (classes[light!] ?? 0) > 0 ? light!.rawValue : "unknown",
                        classes: Dictionary(uniqueKeysWithValues: classes.map { ($0.key.rawValue, $0.value) }))
        // The trial picture, as Auto measures (`EditAnalysis.longEdge`).
        let full = CIImage(cgImage: cg)
        let k = EditAnalysis.longEdge / Double(max(cg.width, cg.height))
        let trial = full.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        let e = trial.extent.integral
        let (w, h) = (Int(e.width), Int(e.height))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(trial, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
        let lumas = (0..<(w * h)).map { AutoAdjust.Scene.luma(px, $0) }
        look.luma = [0.01, 0.05, 0.5, 0.95, 0.99].map { Double(percentile(lumas, $0)) }

        // Whites.
        var sum = SIMD2<Double>(repeating: 0), n = 0
        for i in 0..<(w * h) where (60...97).contains(lumas[i]) {
            let lab = SRGB.lab(Double(px[i * 4]) / 255, Double(px[i * 4 + 1]) / 255, Double(px[i * 4 + 2]) / 255)
            guard hypot(lab.y, lab.z) < 12 else { continue }
            sum += SIMD2(lab.y, lab.z)
            n += 1
        }
        look.whiteShare = Double(n) / Double(w * h)
        if n >= 200 { (look.whiteA, look.whiteB) = (sum.x / Double(n), sum.y / Double(n)) }

        // Faces' skin, as `Scene` finds it.
        guard let parts = try FaceParts.measure(cg), let mask = parts.mask(.skin) else { return look }
        var grid = [Float](repeating: 0, count: w * h)
        EditRenderer.context.render(mask.transformed(by: CGAffineTransform(scaleX: k, y: k)), toBitmap: &grid,
                                    rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
        let m = AutoTuning.faceEdgeMargin
        var faceSkin: [[Int]] = []
        for f in parts.faces {
            let cx = f.bounds.midX / full.extent.width, cy = f.bounds.midY / full.extent.height
            guard cx > m, cx < 1 - m, cy > m, cy < 1 - m else { continue }
            let box = CGRect(x: f.bounds.minX * k, y: f.bounds.minY * k, width: f.bounds.width * k, height: f.bounds.height * k)
            let skin = AutoAdjust.Scene.skinIndices(in: box, grid: grid, width: w, height: h)
            if skin.count >= AutoAdjust.Scene.minSkinPixels { faceSkin.append(skin) }
        }
        look.faces = faceSkin.count
        guard !faceSkin.isEmpty else { return look }
        look.faceLuma = faceSkin.map { Double(percentile($0.map { lumas[$0] }, 0.95)) }.max()
        var angles: [Double] = [], chromas: [Double] = []
        for i in faceSkin.joined() where AutoTuning.skinHueLuma.contains(Double(lumas[i])) {
            let c = Scopes.ycbcr(Double(px[i * 4]) / 255, Double(px[i * 4 + 1]) / 255, Double(px[i * 4 + 2]) / 255)
            let angle = atan2(c.cr, c.cb) * 180 / .pi
            guard AutoTuning.skinHueAngles.contains(angle) else { continue }
            angles.append(angle)
            chromas.append(hypot(c.cb, c.cr))
        }
        guard angles.count >= AutoAdjust.Scene.minSkinPixels * 3 else { return look }
        look.skinEdge = weightedPercentile(angles, chromas, 0.95)
        look.skinMedian = weightedPercentile(angles, chromas, 0.5)
        look.skinChroma = 100 * Double(percentile(chromas.map(Float.init), 0.5))
        return look
    }

    /// `cg`, written to `build/auto-data/looks/<set>/<name>.png` with LIGHTSMITH_LOOK_SAVE=1, for
    /// `tools/area-stats.py` (the iPhone's carry GPS: they stay in build/, never shared).
    static func kept(_ cg: CGImage, set: String, name: String) throws -> CGImage {
        guard ProcessInfo.processInfo.environment["LIGHTSMITH_LOOK_SAVE"] == "1" else { return cg }
        let folder = try AutoReference.dataFile("looks").appendingPathComponent(set, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(name).png") as CFURL
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return cg
    }

    /// `image` at `pictureLongEdge` as an sRGB CGImage.
    static func picture(_ image: CIImage) throws -> CGImage {
        let k = pictureLongEdge / max(image.extent.width, image.extent.height)
        let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: min(k, 1), kCIInputAspectRatioKey: 1])
        let moved = scaled.transformed(by: CGAffineTransform(translationX: -scaled.extent.minX, y: -scaled.extent.minY))
        return try XCTUnwrap(EditRenderer.context.createCGImage(moved, from: moved.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
    }

    func testAppleLook() throws {
        let env = ProcessInfo.processInfo.environment
        let iphone = env["LIGHTSMITH_IPHONE_DIR"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let samples = env["LIGHTSMITH_SAMPLES"] == "1" ? WhiteBalancePairsTests.photoURLs : []
        guard iphone != nil || !samples.isEmpty else { throw XCTSkip("Set LIGHTSMITH_IPHONE_DIR or LIGHTSMITH_SAMPLES=1.") }
        var looks: [Look] = []
        if let iphone {
            let files = try FileManager.default.contentsOfDirectory(at: iphone, includingPropertiesForKeys: nil)
                .filter { ["heic", "heif", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            looks += try AutoReference.eachPhoto(files) { url -> Look? in
                guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
                let name = url.deletingPathExtension().lastPathComponent
                return try Self.look(Self.kept(Self.picture(image), set: "iphone", name: name), set: "iphone", name: name)
            }.compactMap { $0 }
        }
        looks += try AutoReference.eachPhoto(samples) { url -> [Look] in
            let source = try EditRenderer.Source(url: url)
            let name = url.deletingPathExtension().lastPathComponent
            let masks = try EditMasks.measure(source)
            var sets = try IPhoneBrightness.variants(source, masks: masks).map { ($0.name, $0.settings) }
            if let owner = AutoReference.edit(for: url) { sets.append(("owner", owner)) }
            let scale = source.scale(forLongEdge: Self.pictureLongEdge)
            return try sets.map { set, s in
                let analysis = EditAnalysis.isNeeded(for: s) ? try EditAnalysis.analyze(source, settings: s) : nil
                let image = try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
                return try Self.look(Self.kept(Self.picture(image), set: set, name: name), set: set, name: name)
            }
        }.flatMap { $0 }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(looks).write(to: try AutoReference.dataFile("apple-look.json"))
        print(Self.summary(looks))
    }

    /// Medians per set, overall and by light, with the count each median is over.
    static func summary(_ looks: [Look]) -> String {
        func median(_ xs: [Double?]) -> String {
            let v = xs.compactMap { $0 }.sorted()
            return v.isEmpty ? "     -     " : String(format: "%6.1f (%3d)", v[v.count / 2], v.count)
        }
        var out = "LOOK set    light     n   | skin edge    skin median  skin chroma  face luma   | white a*     white b*    | p5 luma      p50 luma     p99 luma\n"
        let lights = ["all"] + AutoAdjust.SceneClass.lights.map(\.rawValue) + ["unknown"]
        for set in ["iphone", "auto", "owner"] {
            for light in lights {
                let mine = looks.filter { $0.set == set && (light == "all" || $0.light == light) }
                guard !mine.isEmpty else { continue }
                out += String(format: "LOOK %-7@ %-8@ %3d | %@ %@ %@ %@ | %@ %@ | %@ %@ %@\n", set as NSString, light as NSString, mine.count,
                              median(mine.map(\.skinEdge)), median(mine.map(\.skinMedian)), median(mine.map(\.skinChroma)),
                              median(mine.map(\.faceLuma)), median(mine.map(\.whiteA)), median(mine.map(\.whiteB)),
                              median(mine.map { $0.luma[1] }), median(mine.map { $0.luma[2] }), median(mine.map { $0.luma[4] }))
            }
        }
        return out
    }
}
