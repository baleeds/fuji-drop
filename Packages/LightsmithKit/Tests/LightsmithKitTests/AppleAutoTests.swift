import CoreImage
@testable import LightsmithKit
import XCTest

/// How Apple's auto-adjust (`CIImage.autoAdjustmentFilters`, behind Photos' Auto Enhance)
/// compares with the owner's edits and Lightsmith' Auto (`docs/AUTO-PLAN.md`). Apple returns
/// filters, not an exposure, so each result is put on one scale: the exposure at which Lightsmith'
/// plain Neutral render (no Highlights or Shadows) has the same median luma. Apple's filters run
/// on the photo as it opens on Neutral. Writes `build/auto-data/apple-auto.json` and Apple's
/// pictures into `build/auto-sheets/apple/`. Needs LIGHTSMITH_SAMPLES=1 and the owner's edits.
final class AppleAutoTests: XCTestCase {
    func testAppleAutoAgainstTheOwner() throws {
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits and LIGHTSMITH_SAMPLES=1.") }
        let sheets = FilmPathProbeTests.repoRoot.appendingPathComponent("build/auto-sheets/apple", isDirectory: true)
        try FileManager.default.createDirectory(at: sheets, withIntermediateDirectories: true)
        var rows: [[String: Any]] = []
        var errors: [String: [Double]] = [:]
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let owner = try XCTUnwrap(AutoReference.edit(for: url))
            let sample = url.deletingPathExtension().lastPathComponent
            let base = AutoAdjust.Scene.decodeSettings(for: owner, on: source)
            let full = try EditRenderer.decode(source, settings: base, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
            let analysis = EditAnalysis.analyze(decoded: full, settings: base)
            let small = AutoAdjust.Scene.held(full.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: 768 / max(full.extent.width, full.extent.height), kCIInputAspectRatioKey: 1]))

            func picture(_ e: Double, _ h: Double, _ s: Double) -> CIImage {
                var v = AutoAdjust.Values()
                (v.exposure, v.highlights, v.shadows, v.temperature, v.tint) = (e, h, s, owner.temperature, owner.tint)
                let settings = v.applied(to: base)
                return EditRenderer.finish(EditRenderer.approximate(small, decodedWith: base, as: settings, source: source),
                                           settings: settings, analysis: analysis)
            }
            func median(_ image: CIImage) -> Double {
                let e = small.extent.integral
                let w = Int(e.width), h = Int(e.height)
                var px = [UInt8](repeating: 0, count: w * h * 4)
                EditRenderer.context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
                let luma = (0..<(w * h)).map { i in
                    Float(100 * SRGB.luma(Double(px[i * 4]) / 255, Double(px[i * 4 + 1]) / 255, Double(px[i * 4 + 2]) / 255))
                }
                return Double(percentile(luma, 0.5))
            }
            /// The plain Neutral exposure with the same median as `image`.
            func equivalent(_ image: CIImage) -> Double {
                let target = median(image)
                var lo = -3.0, hi = 3.0
                for _ in 0..<14 {
                    let mid = (lo + hi) / 2
                    if median(picture(mid, 0, 0)) < target { lo = mid } else { hi = mid }
                }
                return (lo + hi) / 2
            }

            // Apple's auto-adjust on the photo as it opens (Neutral, nothing applied), as an
            // sRGB picture, the way Photos sees a finished image.
            let opened = picture(0, 0, 0)
            guard let cg = EditRenderer.context.createCGImage(opened, from: small.extent.integral, format: .RGBA8,
                                                               colorSpace: SRGB.space) else { continue }
            let photo = CIImage(cgImage: cg)
            let filters = photo.autoAdjustmentFilters(options: [.redEye: false])
            var apple = photo
            var chain: [String] = []
            for f in filters {
                f.setValue(apple, forKey: kCIInputImageKey)
                apple = f.outputImage ?? apple
                let params = f.inputKeys.filter { $0 != kCIInputImageKey }.map { k -> String in
                    let v = f.value(forKey: k)
                    if let n = v as? NSNumber { return "\(k)=\(String(format: "%.2f", n.doubleValue))" }
                    if let vec = v as? CIVector { return "\(k)=(\((0..<vec.count).map { String(format: "%.2f", vec.value(at: $0)) }.joined(separator: ",")))" }
                    return k
                }
                chain.append("\(f.name)[\(params.joined(separator: " "))]")
            }
            if let out = EditRenderer.context.createCGImage(apple, from: photo.extent, format: .RGBA8, colorSpace: SRGB.space) {
                try LocalFiles.jpegData(out)?.write(to: sheets.appendingPathComponent("\(sample).jpg"))
            }

            let auto = try AutoAdjust.solve(source, settings: owner).values
            let eqOwner = equivalent(picture(owner.exposure, owner.highlights, owner.shadows))
            let eqApple = equivalent(apple)
            let eqAuto = equivalent(picture(auto.exposure, auto.highlights, auto.shadows))
            let eqOpened = equivalent(opened)
            errors["apple", default: []].append(abs(eqApple - eqOwner))
            errors["auto", default: []].append(abs(eqAuto - eqOwner))
            errors["opened", default: []].append(abs(eqOpened - eqOwner))
            rows.append(["sample": sample, "owner": eqOwner, "apple": eqApple, "auto": eqAuto, "opened": eqOpened, "filters": chain])
            print(String(format: "%@ equivalent exposure: owner %+.2f  apple %+.2f  auto %+.2f  | %@", sample, eqOwner, eqApple, eqAuto,
                         chain.joined(separator: " ")))
        }
        func mean(_ k: String) -> Double { (errors[k] ?? []).reduce(0, +) / Double(max(errors[k]?.count ?? 1, 1)) }
        print(String(format: "Mean error vs the owner (equivalent exposure): opened %.2f, Apple %.2f, Lightsmith Auto %.2f",
                     mean("opened"), mean("apple"), mean("auto")))
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
            .write(to: try AutoReference.dataFile("apple-auto.json"))
    }
}
