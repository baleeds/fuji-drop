import CoreImage
import Foundation
import XCTest
@testable import LightsmithKit

/// Can our sliders make the iPhone's tone? (Dec 21, `docs/AUTO-PLAN.md`, Exposure.) The still
/// life's X-T1 rendered with Exposure, Contrast, Highlights, Shadows, Whites and Blacks searched
/// (coordinate descent) until its output per quarter stop of scene light (medians, away from
/// edges) is nearest the iPhone's there (`fit-target.json`, from `IPhoneGainMapProbeTests`'
/// export). Once with the tone curve alone (`areaTone` off), once with Shadows and Highlights on
/// the areas. Writes build/gain-map/fit-<name>.png and fit-result.json.
///
///     LIGHTSMITH_GREYCARD_DIR=~/Pictures/grey-card tools/auto-tests.sh StillLifeSliderFitTests
final class StillLifeSliderFitTests: XCTestCase {
    struct Target: Decodable { let centres: [Double]; let target: [Double]; let counts: [Int] }

    func testFit() throws {
        guard let dir = ProcessInfo.processInfo.environment["LIGHTSMITH_GREYCARD_DIR"] else { throw XCTSkip("Set LIGHTSMITH_GREYCARD_DIR.") }
        let folder = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/gain-map", isDirectory: true)
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("meta.json"))) as? [String: Any])
        let target = try JSONDecoder().decode(Target.self, from: Data(contentsOf: out.appendingPathComponent("fit-target.json")))
        let binData = try Data(contentsOf: out.appendingPathComponent("fit-bins.i16"))
        let bins: [Int16] = binData.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let (w, h) = (try XCTUnwrap(meta["width"] as? Int), try XCTUnwrap(meta["height"] as? Int))
        XCTAssertEqual(bins.count, w * h)

        let source = try EditRenderer.Source(url: folder.appendingPathComponent(meta["raf"] as? String ?? "DSCF3856.RAF"))
        let masks = try EditMasks.measure(source)
        var auto = try AutoAdjust.solve(source, settings: .unedited(source)).withRegions(masks).settings
        (auto.lensDistortion, auto.straighten, auto.vertical, auto.horizontal) = (0, 0, 0, 0)
        let scale = source.scale(forLongEdge: IPhoneGainMapProbeTests.longEdge)
        let nb = target.centres.count

        var decodes: [Double: (CIImage, EditAnalysis?)] = [:]
        /// Each bin's median output (stops, log2 linear luma) for `s`.
        func curve(_ s: EditSettings) throws -> [Double] {
            let key = (s.exposure * 1000).rounded() / 1000
            if decodes[key] == nil {
                let d = try EditRenderer.decode(source, settings: s, scale: scale)
                decodes[key] = (AutoAdjust.Scene.held(d), try EditAnalysis.analyze(source, settings: s))
            }
            let (decoded, analysis) = decodes[key]!
            let image = try EditRenderer.render(source, decoded: decoded, settings: s, analysis: analysis, masks: masks)
            let e = image.extent.integral
            XCTAssertEqual(Int(e.width), w); XCTAssertEqual(Int(e.height), h)
            let px = EditRenderer.rgbaFloats(image, bounds: e, colorSpace: EditRenderer.linearSRGB)
            var per = [[Float]](repeating: [], count: nb)
            for i in 0..<(w * h) where bins[i] >= 0 {
                let l = SRGB.luma(Double(px[i * 4]), Double(px[i * 4 + 1]), Double(px[i * 4 + 2]))
                per[Int(bins[i])].append(Float(log2(max(l, 1.0 / 4096))))
            }
            return per.map { v in v.isEmpty ? 0 : Double(v.sorted()[v.count / 2]) }
        }
        let weight = target.counts.map(Double.init), total = weight.reduce(0, +)
        func error(_ c: [Double]) -> Double {
            sqrt(zip(zip(c, target.target), weight).map { ($0.0 - $0.1) * ($0.0 - $0.1) * $1 }.reduce(0, +) / total)
        }

        if ProcessInfo.processInfo.environment["LIGHTSMITH_STRETCH"] != nil {
            try stretch(auto, curve: curve, error: error, target: target, source: source, masks: masks, scale: scale)
            return
        }

        typealias Slider = WritableKeyPath<EditSettings, Double>
        let sliders: [(String, Slider, ClosedRange<Double>)] = [
            ("exposure", \.exposure, -2...2), ("contrast", \.contrast, -1...1), ("highlights", \.highlights, -1...1),
            ("shadows", \.shadows, -1...1), ("whites", \.whites, -1...1), ("blacks", \.blacks, -1...1),
        ]
        var results: [[String: Any]] = []
        // Which sliders do the work: each set searched on its own (the tone curve alone), then all
        // with Shadows and Highlights on the areas.
        let all = sliders.map(\.0)
        let configs: [(String, Bool, [String])] = [
            ("exposure", false, ["exposure"]), ("contrast", false, ["exposure", "contrast"]),
            ("contrast-highlights", false, ["exposure", "contrast", "highlights"]),
            ("contrast-hl-shadows", false, ["exposure", "contrast", "highlights", "shadows"]),
            ("no-contrast", false, ["exposure", "highlights", "shadows", "whites", "blacks"]),
            ("curve", false, all), ("areas", true, all),
        ]
        for (name, area, use) in configs {
            let sliders = sliders.filter { use.contains($0.0) }
            var s = auto
            for (_, path, _) in sliders where path != \.exposure { s[keyPath: path] = 0 }
            s.areaTone = area
            (s.shadowsLocal, s.highlightsLocal) = (nil, nil)
            var best = error(try curve(s))
            let start = best
            var renders = 1
            for step in [0.4, 0.2, 0.1, 0.05, 0.025] {
                var improved = true
                while improved {
                    improved = false
                    for (_, path, range) in sliders {
                        for dir in [1.0, -1.0] {
                            var t = s
                            let v = min(max(s[keyPath: path] + dir * step, range.lowerBound), range.upperBound)
                            guard v != s[keyPath: path] else { continue }
                            t[keyPath: path] = v
                            let err = error(try curve(t)); renders += 1
                            if err < best - 1e-4 { (s, best, improved) = (t, err, true); break }
                        }
                    }
                }
            }
            let fitted = try curve(s), autoCurve = try curve(auto)
            let mid = log2(0.18)
            print(String(format: "FIT %@: error %.3f stops (Auto %.3f, start %.3f), %d renders", name, best, error(autoCurve), start, renders))
            print("FIT   " + sliders.map { String(format: "%@ %+.3f", $0.0, s[keyPath: $0.1]) }.joined(separator: ", "))
            print("FIT   scene → iPhone | fitted | Auto (stops from mid-grey; pixels)")
            for i in 0..<nb where target.counts[i] > 0 {
                print(String(format: "FIT   %+.2f → %+.2f | %+.2f | %+.2f  (%d)", target.centres[i] - mid, target.target[i] - mid,
                             fitted[i] - mid, autoCurve[i] - mid, target.counts[i]))
            }
            let image = try EditRenderer.render(source, decoded: decodes[(s.exposure * 1000).rounded() / 1000]!.0, settings: s,
                                                analysis: decodes[(s.exposure * 1000).rounded() / 1000]!.1, masks: masks)
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
            let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(out.appendingPathComponent("fit-\(name).png") as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            results.append(["name": name, "error": best, "autoError": error(autoCurve),
                            "settings": Dictionary(uniqueKeysWithValues: sliders.map { ($0.0, s[keyPath: $0.1]) }),
                            "auto": Dictionary(uniqueKeysWithValues: sliders.map { ($0.0, auto[keyPath: $0.1]) }),
                            "fitted": fitted, "autoCurve": autoCurve])
        }
        try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]).write(to: out.appendingPathComponent("fit-result.json"))
    }

    /// Recover, then stretch (Dec 22 idea): today's Auto, then the Contrast that gives back a share
    /// `k` of the spread (p10–p90 of display luma, 0–100) its Highlights and Shadows took; each
    /// curve against the iPhone's. `LIGHTSMITH_STRETCH=1`.
    func stretch(_ auto: EditSettings, curve: (EditSettings) throws -> [Double], error: ([Double]) -> Double,
                 target: Target, source: EditRenderer.Source, masks: EditMasks, scale: Double) throws {
        let decoded = try EditRenderer.decode(source, settings: auto, scale: scale)
        let held = AutoAdjust.Scene.held(decoded), analysis = try EditAnalysis.analyze(source, settings: auto)
        func lumas(_ s: EditSettings) throws -> [Double] {
            let image = try EditRenderer.render(source, decoded: held, settings: s, analysis: analysis, masks: masks)
            let px = EditRenderer.rgbaFloats(image, bounds: image.extent.integral, colorSpace: EditRenderer.linearSRGB)
            return stride(from: 0, to: px.count, by: 4).map {
                100 * SRGB.encode(SRGB.luma(Double(px[$0]), Double(px[$0 + 1]), Double(px[$0 + 2])))
            }.sorted()
        }
        func pct(_ v: [Double], _ p: Double) -> Double { v[min(v.count - 1, Int(p * Double(v.count)))] }
        func spread(_ s: EditSettings) throws -> Double { let v = try lumas(s); return pct(v, 0.9) - pct(v, 0.1) }
        func ends(_ s: EditSettings) throws -> String {
            let v = try lumas(s)
            return String(format: "p1 %.1f p10 %.1f p50 %.1f p90 %.1f p99 %.1f", pct(v, 0.01), pct(v, 0.1), pct(v, 0.5), pct(v, 0.9), pct(v, 0.99))
        }
        var before = auto
        (before.highlights, before.shadows) = (0, 0)
        let (s0, s1) = (try spread(before), try spread(auto))
        print(String(format: "STRETCH Auto: highlights %+.2f shadows %+.2f contrast %+.2f areaTone %@; spread %.1f before recovery, %.1f after",
                     auto.highlights, auto.shadows, auto.contrast, auto.areaTone ? "on" : "off", s0, s1))
        var rows: [(String, EditSettings)] = [("before recovery", before), ("Auto", auto)]
        for k in [0.5, 1.0] {
            let goal = s1 + k * (s0 - s1)
            var (a, b) = (auto.contrast, 1.0)
            for _ in 0..<10 {
                let m = (a + b) / 2; var t = auto; t.contrast = m
                if try spread(t) < goal { a = m } else { b = m }
            }
            var t = auto; t.contrast = (a + b) / 2
            rows.append((String(format: "stretch k %.1f", k), t))
        }
        let mid = log2(0.18)
        let curves = try rows.map { try curve($0.1) }
        for ((name, s), c) in zip(rows, curves) {
            print(String(format: "STRETCH %@: contrast %+.2f, error %.3f stops; %@", name, s.contrast, error(c), try ends(s)))
        }
        print("STRETCH scene → iPhone | " + rows.map(\.0).joined(separator: " | ") + "  (stops from mid-grey; pixels)")
        for i in target.centres.indices where target.counts[i] > 0 {
            print(String(format: "STRETCH %+.2f → %+.2f", target.centres[i] - mid, target.target[i] - mid)
                  + curves.map { String(format: " | %+.2f", $0[i] - mid) }.joined() + "  (\(target.counts[i]))")
        }
    }
}
