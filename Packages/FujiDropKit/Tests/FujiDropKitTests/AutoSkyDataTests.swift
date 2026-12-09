import CoreImage
import Foundation
@testable import FujiDropKit
import XCTest

/// The sky pulled until its detail is back (`AutoSky`): what's needed to check it against the
/// owner's landscape edits, and a sheet to judge it by. For every photo with a sky Auto's
/// recipe would treat (`AutoRegionTuning.skyCoverage`, no portrait faces):
///
/// - the light read apart (`AutoSky.Reading`: the meter as today, without the sky, and on the
///   sky alone, stops from mid-grey; the sky's gap over the land) and the light classes;
/// - the sky's and the land's luma (median and 90th percentile, 0–100) in the picture as it
///   opens, Auto today, Auto with the sky pulled, and the owner's edit where there is one
///   (with the owner's Exposure and Sky Exposure);
/// - the pictures, 640 px, side by side in `build/sky-sheets/index.html`.
///
/// Writes `build/auto-data/sky-data.json`. Photos: `AutoReference.rafs` (FUJIDROP_SAMPLES=1:
/// `samples/*.RAF` and `samples/edits/`, plus FUJIDROP_TEST_RAF) and, with FUJIDROP_RAF_DIR set,
/// every RAF and DNG under it (a folder of new landscape edits, AAE or JSON beside each).
/// FUJIDROP_ONLY narrows either to the names given. Skipped without photos.
final class AutoSkyDataTests: XCTestCase {
    static let longEdge = 640.0

    func testDumpSkyData() throws {
        let env = ProcessInfo.processInfo.environment
        var urls = AutoReference.selectedRAFs
        if env["FUJIDROP_RAF_DIR"] != nil { urls += try AutoReference.rafsUnderFolder() }
        var seenPaths = Set<String>()
        urls = urls.filter { seenPaths.insert($0.standardizedFileURL.path).inserted }
        guard !urls.isEmpty else { throw XCTSkip("Set FUJIDROP_SAMPLES=1, FUJIDROP_TEST_RAF or FUJIDROP_RAF_DIR.") }
        // A sheet folder per photo: Fuji's numbers repeat across cards, so a second DSCF0547 gets "DSCF0547-2".
        var seenNames: [String: Int] = [:]
        let folders = Dictionary(uniqueKeysWithValues: urls.map { url -> (URL, String) in
            let name = url.deletingPathExtension().lastPathComponent
            seenNames[name, default: 0] += 1
            return (url, seenNames[name]! == 1 ? name : "\(name)-\(seenNames[name]!)")
        })
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/sky-sheets", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let rows = try AutoReference.eachPhoto(urls) { try Self.row(for: $0, folder: folders[$0]!, into: out) }.compactMap { $0 }
        let json = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: try AutoReference.dataFile("sky-data.json"))
        try Self.html(rows).write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        print("Sky data: \(rows.count) of \(urls.count) photos with a sky; build/auto-data/sky-data.json, \(out.path)/index.html")
        print("photo      light          sky%  gap    sky p50: today / pulled / owner   sky p90: today / pulled / owner   sky exp: recipe / pulled / owner")
        for r in rows {
            let l = r["luma"] as! [String: [String: Double]]
            func p(_ k: String, _ q: String) -> String { l[k]?[q].map { String(format: "%3.0f", $0) } ?? "  –" }
            let sky = r["skyExposure"] as! [String: Double]
            print(String(format: "%-10@ %-14@ %4.0f  %+.2f  %@ / %@ / %@               %@ / %@ / %@               %+.2f / %+.2f / %@",
                         r["photo"] as! String, r["light"] as! String, (r["sky"] as! Double) * 100,
                         (r["reading"] as! [String: Double])["skyMinusLand"]!,
                         p("today", "skyP50"), p("pulled", "skyP50"), p("owner", "skyP50"),
                         p("today", "skyP90"), p("pulled", "skyP90"), p("owner", "skyP90"),
                         sky["recipe"]!, sky["pulled"]!, sky["owner"].map { String(format: "%+.2f", $0) } ?? "–"))
        }
    }

    /// One photo's row, its pictures written into `folder` in `out`; nil without a sky Auto would treat.
    static func row(for url: URL, folder folderName: String, into out: URL) throws -> [String: Any]? {
        let source = try EditRenderer.Source(url: url)
        let name = url.deletingPathExtension().lastPathComponent
        let masks = try EditMasks.measure(source)
        guard let map = masks.scene?.maps[.sky] else { return nil }
        let opened = EditSettings.unedited(source)
        let solved = try AutoAdjust.solve(source, settings: opened)
        var found = AutoAdjust.Found(masks)
        found.portraitFaces = solved.scene?.faces.count ?? 0
        guard found.isLandscape, let scene = solved.scene, let reading = scene.skyReading(map) else { return nil }
        let today = solved.withRegions(masks, skyPull: false)
        let pulled = solved.withRegions(masks, skyPull: true)
        let owner = AutoReference.edit(for: url)

        let folder = out.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var luma: [String: [String: Double]] = [:]
        var pictures: [[String: String]] = []
        var analyses: [EditAnalysis] = []
        let scale = source.scale(forLongEdge: longEdge)
        for (key, label, settings) in [("opened", "Opened", opened), ("today", "Auto today", today.settings),
                                       ("pulled", "Sky pulled", pulled.settings),
                                       ("owner", "Owner", owner)] as [(String, String, EditSettings?)] {
            guard let settings else { continue }
            var analysis = analyses.first { $0.matches(settings) }
            if analysis == nil, EditAnalysis.isNeeded(for: settings) {
                let a = try EditAnalysis.analyze(source, settings: settings)
                analyses.append(a)
                analysis = a
            }
            let image = try EditRenderer.render(source, settings: settings, scale: scale, analysis: analysis, masks: masks)
            let measured = try measure(image, sky: map)
            luma[key] = measured.luma
            try AutoSheetTests.write(measured.picture, to: folder.appendingPathComponent("\(key).jpg"))
            pictures.append(["file": "\(folderName)/\(key).jpg", "label": label])
        }

        func meter(_ m: AutoAdjust.Meter) -> [String: Any] { ["mean": m.mean, "brightEnd": m.brightEnd, "darkEnd": m.darkEnd, "subject": m.subject] }
        let lights = scene.classes.filter { AutoAdjust.SceneClass.lights.contains($0.key) }.sorted { $0.value > $1.value }
        var skyExposure: [String: Double] = ["recipe": today.settings[.sky].exposure, "pulled": pulled.settings[.sky].exposure]
        var exposure: [String: Double] = ["today": today.values.exposure]
        if let owner {
            skyExposure["owner"] = owner[.sky].exposure
            exposure["owner"] = owner.exposure
            exposure["ownerTotal"] = owner.baseExposure + owner.exposure - opened.baseExposure
        }
        return [
            "photo": name,
            "light": lights.first.map { String(format: "%@ %.2f", $0.key.rawValue, $0.value) } ?? "–",
            "classes": Dictionary(uniqueKeysWithValues: scene.classes.map { ($0.key.rawValue, $0.value) }),
            "sky": reading.sky,
            "reading": ["landMinusWhole": reading.land.mean - reading.whole.mean, "skyMinusLand": reading.gap],
            "meters": ["whole": meter(reading.whole), "land": meter(reading.land), "sky": meter(reading.skyMeter)],
            "exposure": exposure,
            "skyExposure": skyExposure,
            "luma": luma,
            "notes": pulled.notes,
            "pictures": pictures,
        ]
    }

    /// `image` as an sRGB picture, and the sky's and land's luma (median, 90th percentile) in
    /// it, by `sky` (the Sky map, any size) fitted over it.
    static func measure(_ image: CIImage, sky: CIImage) throws -> (picture: CGImage, luma: [String: Double]) {
        let e = image.extent.integral
        let w = Int(e.width), h = Int(e.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
        let cg = try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: SRGB.space,
                                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                       provider: try XCTUnwrap(CGDataProvider(data: Data(px) as CFData)), decode: nil,
                                       shouldInterpolate: false, intent: .defaultIntent))
        let fitted = sky.fitted(to: e)
        var m = [Float](repeating: 0, count: w * h)
        EditRenderer.context.render(fitted, toBitmap: &m, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
        var skyLuma: [Float] = [], landLuma: [Float] = []
        for i in 0..<(w * h) {
            let l = AutoAdjust.Scene.luma(px, i)
            if m[i] > 0.5 { skyLuma.append(l) } else if m[i] < 0.1 { landLuma.append(l) }
        }
        // Along the horizon (`AutoSky.horizon`), as Auto measures it.
        let band = AutoSky.horizon(m, width: w, height: h)
        let horizonSky = band.sky.map { AutoAdjust.Scene.luma(px, $0) }, horizonLand = band.land.map { AutoAdjust.Scene.luma(px, $0) }
        // Keys only where there are pixels: JSON has no NaN.
        var luma: [String: Double] = [:]
        for (key, v) in [("sky", skyLuma), ("land", landLuma), ("horizonSky", horizonSky), ("horizonLand", horizonLand)] where !v.isEmpty {
            (luma[key + "P50"], luma[key + "P90"]) = (Double(percentile(v, 0.5)), Double(percentile(v, 0.9)))
        }
        return (cg, luma)
    }

    static func html(_ rows: [[String: Any]]) -> String {
        let esc = AutoReference.esc
        var body = "<p class=note>Luma is the median, 0–100, as the waveform shows it. Sky pulled: Sky Exposure down until nearly all the white that can come back has.</p>"
        for r in rows {
            let luma = r["luma"] as? [String: [String: Double]] ?? [:]
            body += "<section><h2>\(esc(r["photo"] as? String ?? "")) · \(esc(r["light"] as? String ?? ""))</h2><div class=strip>"
            for p in r["pictures"] as? [[String: String]] ?? [] {
                let key = URL(fileURLWithPath: p["file"]!).deletingPathExtension().lastPathComponent
                func p50(_ k: String) -> String { luma[key]?[k].map { String(format: "%.0f", $0) } ?? "–" }
                let l = luma[key] == nil ? "" : " · sky \(p50("skyP50")), land \(p50("landP50"))"
                body += "<figure><img loading=lazy src=\"\(esc(p["file"]!))\"><figcaption>\(esc(p["label"]!))\(l)</figcaption></figure>"
            }
            body += "</div>"
            for n in r["notes"] as? [String] ?? [] where n.hasPrefix("sky") {
                body += "<p class=note>\(esc(n))</p>"
            }
            body += "</section>"
        }
        return AutoReference.page(title: "Sky and land metered apart", body: body)
    }
}
