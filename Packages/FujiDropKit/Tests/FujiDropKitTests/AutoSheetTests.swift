import CoreImage
@testable import FujiDropKit
import XCTest

/// Auto's values and caps, on no RAF (runs on CI).
final class AutoAdjustTests: XCTestCase {
    func testValuesRoundTripThroughSettings() {
        var s = EditSettings()
        (s.contrast, s.stock, s.crop) = (0.3, "portra400", .init(x: 0.1, y: 0.1, width: 0.5, height: 0.5))
        var v = AutoAdjust.Values()
        (v.exposure, v.highlights, v.shadows, v.vibrance, v.temperature, v.tint) = (0.4, -0.3, 0.2, 0.1, 4800, 6)
        let applied = v.applied(to: s)
        XCTAssertEqual(AutoAdjust.Values(applied), v)
        // Everything Auto doesn't set is kept.
        XCTAssertEqual(applied.contrast, 0.3)
        XCTAssertEqual(applied.stock, "portra400")
        XCTAssertEqual(applied.crop, s.crop)
    }

    func testCaps() {
        var v = AutoAdjust.Values()
        (v.exposure, v.highlights, v.shadows, v.vibrance) = (3, 0.5, -0.4, 0.9)
        (v.temperature, v.tint) = (2000, -80)
        let l = v.limited(asShotTemperature: 5000, asShotTint: 10)
        XCTAssertEqual(l.exposure, AutoTuning.exposureCap)
        XCTAssertEqual(l.highlights, 0)
        XCTAssertEqual(l.shadows, 0)
        XCTAssertEqual(l.vibrance, AutoTuning.vibranceRange.upperBound)
        // 200 mireds as shot; at most 150 warmer.
        XCTAssertEqual(1e6 / l.temperature!, 200 + AutoTuning.temperatureCapMireds, accuracy: 1e-6)
        XCTAssertEqual(l.tint, 10 - AutoTuning.tintCap)
        XCTAssertNil(AutoAdjust.Values().limited(asShotTemperature: 5000, asShotTint: 0).temperature)
    }

    func testReadsTheOwnersEditFromAnAAE() throws {
        var s = EditSettings()
        (s.exposure, s.temperature, s.shadows) = (0.5, 4300, 0.35)
        let plist: [String: Any] = ["adjustmentFormatIdentifier": EditSettings.photosFormat.identifier,
                                    "adjustmentFormatVersion": EditSettings.photosFormat.version, "adjustmentData": try s.encoded()]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        XCTAssertEqual(AutoReference.settings(fromAAE: data), s)
        let other = try PropertyListSerialization.data(
            fromPropertyList: ["adjustmentFormatIdentifier": "com.apple.photo", "adjustmentData": Data()] as [String: Any],
            format: .xml, options: 0)
        XCTAssertNil(AutoReference.settings(fromAAE: other))
        // An edit from before the film engine opens on Standard but wasn't made on it.
        let older = try PropertyListSerialization.data(
            fromPropertyList: ["adjustmentFormatIdentifier": EditSettings.photosFormat.identifier,
                               "adjustmentFormatVersion": EditSettings.photosFormat.version,
                               "adjustmentData": Data(#"{"version":8,"exposure":0.5}"#.utf8)] as [String: Any],
            format: .xml, options: 0)
        XCTAssertNil(AutoReference.settings(fromAAE: older))
    }
}

/// Auto's contact sheets (`docs/AUTO-PLAN.md`, A0), for the owner's review. For every sample
/// (`AutoReference.rafs`) writes into `build/auto-sheets/` (git-ignored, 640 px): the camera's
/// JPEG, the edit as it opens, Auto on that, and where the owner has edited the frame
/// (`AutoReference`) their edit and Auto on it (their stock, masks and the rest kept). Plus
/// `index.html` to look through them and `index.json` with every value and error.
///
/// Also A1's gate (`docs/AUTO-PLAN.md`): against the owner's edits, Auto's mean error per value
/// beside the opening values and the owner's average edit on every photo. Auto's constants are
/// medians of these same edits, so it's in-sample: a check, not proof (new edits are the test).
/// Needs FUJIDROP_SAMPLES=1; skipped otherwise (and on CI).
final class AutoSheetTests: XCTestCase {
    static let longEdge = 640.0
    static let keys = ["exposure", "temperature", "tint", "highlights", "shadows", "vibrance"]

    func testAutoOnTheSamples() throws {
        let urls = AutoReference.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set FUJIDROP_SAMPLES=1 (samples/*.RAF, samples/edits/) or FUJIDROP_TEST_RAF.") }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/auto-sheets", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        var totals: [String: (opened: Double, average: Double, auto: Double)] = [:]
        // The owner's average edit: their usual push and style (+0.5 EV, Highlights −0.19,
        // Shadows +0.20: medians of their first 17 edits), as one would set them blind.
        var average = AutoAdjust.Values()
        (average.exposure, average.highlights, average.shadows, average.vibrance) = (0.5, -0.19, 0.20, AutoTuning.targets.vibrance)
        // Per photo: its row, and its errors (opened, average, auto) where the owner edited it.
        typealias Errors = (opened: [String: Double], average: [String: Double], auto: [String: Double])
        let photos = try AutoReference.eachPhoto(urls) { url -> (row: [String: Any], errors: Errors?) in
            let source = try EditRenderer.Source(url: url)
            let sample = url.deletingPathExtension().lastPathComponent
            let folder = out.appendingPathComponent(sample, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let scale = source.scale(forLongEdge: Self.longEdge)

            var images: [[String: String]] = []
            if let camera = ImageLoading.embeddedJPEG(inRAF: url, maxPixelSize: Int(Self.longEdge)) {
                try Self.write(camera, to: folder.appendingPathComponent("camera.jpg"))
                images.append(["file": "\(sample)/camera.jpg", "label": "Camera JPEG"])
            }
            // The photo's analyses and masks, measured once and shared by its four pictures
            // (`render` checks they suit each one's settings and measures again if not).
            var analyses: [EditAnalysis] = []
            var masks: EditMasks?
            func sheet(_ s: EditSettings, _ name: String, _ label: String) throws {
                var analysis = analyses.first { $0.matches(s) }
                if analysis == nil, EditAnalysis.isNeeded(for: s) {
                    let a = try EditAnalysis.analyze(source, settings: s)
                    analyses.append(a)
                    analysis = a
                }
                if masks == nil, s.needsMasks {
                    masks = try EditMasks.measure(source, baseExposure: s.baseExposure, scene: s.usesScene,
                                                  faces: s.needsFaceParts, subject: s.usesSubject)
                }
                let image = try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
                let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                                         colorSpace: SRGB.space))
                try Self.write(cg, to: folder.appendingPathComponent("\(name).jpg"))
                images.append(["file": "\(sample)/\(name).jpg", "label": label])
            }

            let opened = EditSettings.unedited(source)
            let start = Date()
            // Auto with its regions (A5), from the masks the editor would find.
            let all = try EditMasks.measure(source, baseExposure: opened.baseExposure)
            masks = all
            let auto = try AutoAdjust.solve(source, settings: opened).withRegions(.init(all))
            let seconds = Date().timeIntervalSince(start)
            Self.checkCaps(auto.values, source: source, sample)
            try sheet(opened, "opened", "Opened")
            try sheet(auto.settings, "auto", "Auto")
            var row: [String: Any] = ["sample": sample, "iso": source.iso ?? 0, "dr": source.dynamicRangeStops,
                                      "asShot": ["temperature": source.asShotTemperature, "tint": source.asShotTint],
                                      "auto": Self.json(auto.values), "notes": auto.notes, "seconds": seconds]

            var errors: Errors?
            if let owner = AutoReference.edit(for: url) {
                // Auto on the owner's edit: their stock and everything else, Auto's values.
                let ownersAuto = try AutoAdjust.solve(source, settings: owner)
                Self.checkCaps(ownersAuto.values, source: source, sample)
                try sheet(owner, "owner", "Owner")
                try sheet(ownersAuto.settings, "owner-auto", "Auto on owner's stock")
                // "Opened": the owner's edit with Auto's values as an edit opens.
                let before = AutoAdjust.Values().applied(to: owner)
                let openedErrors = AutoReference.errors(AutoAdjust.Values(), of: before, against: owner, source: source)
                let averageErrors = AutoReference.errors(average, of: average.applied(to: owner), against: owner, source: source)
                let autoErrors = AutoReference.errors(ownersAuto.values, of: ownersAuto.settings, against: owner, source: source)
                errors = (openedErrors, averageErrors, autoErrors)
                row["owner"] = Self.json(AutoAdjust.Values(owner))
                row["ownerStock"] = owner.stock
                row["ownerAuto"] = Self.json(ownersAuto.values)
                row["errors"] = ["opened": openedErrors, "auto": autoErrors]
            }
            row["images"] = images
            return (row, errors)
        }
        let rows = photos.map(\.row)
        let referenced = photos.filter { $0.errors != nil }.count
        for e in photos.compactMap(\.errors) {
            for k in Self.keys {
                let t = totals[k] ?? (0, 0, 0)
                totals[k] = (t.opened + e.opened[k]!, t.average + e.average[k]!, t.auto + e.auto[k]!)
            }
        }

        var summary: [String: Any] = ["samples": urls.count, "withOwnersEdit": referenced]
        if referenced > 0 {
            summary["meanError"] = Dictionary(uniqueKeysWithValues: Self.keys.map { k in
                (k, ["opened": totals[k]!.opened / Double(referenced), "average": totals[k]!.average / Double(referenced),
                     "auto": totals[k]!.auto / Double(referenced)])
            })
        }
        let json = try JSONSerialization.data(withJSONObject: ["summary": summary, "rows": rows],
                                              options: [.prettyPrinted, .sortedKeys])
        try json.write(to: out.appendingPathComponent("index.json"))
        try Self.html(rows: rows, summary: summary).write(to: out.appendingPathComponent("index.html"),
                                                          atomically: true, encoding: .utf8)

        print("Auto sheets: \(out.path)/index.html (\(urls.count) samples, \(referenced) with the owner's edit)")
        if referenced > 0 {
            let n = Double(referenced)
            print("Mean error vs the owner (opened / owner's average / auto): " + Self.keys.map { k in
                String(format: "%@ %.2f / %.2f / %.2f", k, totals[k]!.opened / n, totals[k]!.average / n, totals[k]!.auto / n)
            }.joined(separator: ", "))
            XCTAssertLessThan(totals["exposure"]!.auto, totals["exposure"]!.average, "Auto exposure should beat the owner's average push")
        }
    }

    /// Gate 1: Auto never goes past its caps.
    static func checkCaps(_ v: AutoAdjust.Values, source: EditRenderer.Source, _ sample: String,
                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(v.limited(asShotTemperature: source.asShotTemperature, asShotTint: source.asShotTint), v,
                       "\(sample): Auto past its caps", file: file, line: line)
    }

    static func json(_ v: AutoAdjust.Values) -> [String: Any] {
        var d: [String: Any] = ["exposure": v.exposure, "highlights": v.highlights, "shadows": v.shadows, "vibrance": v.vibrance]
        if let t = v.temperature { d["temperature"] = t }
        if let t = v.tint { d["tint"] = t }
        return d
    }

    static func write(_ cg: CGImage, to file: URL) throws {
        try XCTUnwrap(LocalFiles.jpegData(cg)).write(to: file)
    }

    /// One row per sample: its images side by side, then Auto's values (and the owner's) and notes.
    static func html(rows: [[String: Any]], summary: [String: Any]) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        }
        func values(_ d: Any?) -> String {
            guard let d = d as? [String: Any] else { return "" }
            return keys.compactMap { k in
                guard let x = d[k] as? Double else { return nil }
                return k == "temperature" ? String(format: "%@ %.0f K", k, x) : String(format: "%@ %+.2f", k, x)
            }.joined(separator: " · ")
        }
        var body = ""
        if let mean = summary["meanError"] as? [String: [String: Double]] {
            body += "<p class=meta>Mean error vs the owner's edits (opened / owner's average / auto): "
            body += keys.map { k in String(format: "%@ %.2f / %.2f / %.2f", k, mean[k]!["opened"]!, mean[k]!["average"]!, mean[k]!["auto"]!) }
                .joined(separator: " · ") + "</p>"
        }
        for row in rows {
            let sample = row["sample"] as? String ?? ""
            body += "<section><h2>\(esc(sample))</h2><div class=strip>"
            for image in row["images"] as? [[String: String]] ?? [] {
                body += "<figure><img loading=lazy src=\"\(esc(image["file"]!))\"><figcaption>\(esc(image["label"]!))</figcaption></figure>"
            }
            body += "</div><p class=meta>ISO \(row["iso"] ?? "") · DR stops \(row["dr"] ?? "")</p>"
            body += "<p class=meta>Auto: \(esc(values(row["auto"])))</p>"
            if row["owner"] != nil {
                body += "<p class=meta>Owner (\(esc(row["ownerStock"] as? String ?? ""))): \(esc(values(row["owner"])))</p>"
                body += "<p class=meta>Auto on owner's: \(esc(values(row["ownerAuto"])))</p>"
            }
            for note in row["notes"] as? [String] ?? [] { body += "<p class=note>\(esc(note))</p>" }
            body += "</section>"
        }
        return """
        <!doctype html><html><head><meta charset=utf-8><meta name=viewport content="width=device-width, initial-scale=1">
        <title>Auto sheets</title><style>
        :root { color-scheme: light dark; --bg: #fff; --fg: #111; --muted: #666; }
        @media (prefers-color-scheme: dark) { :root { --bg: #111; --fg: #eee; --muted: #999; } }
        body { background: var(--bg); color: var(--fg); font: 14px -apple-system, system-ui, sans-serif; margin: 16px; }
        h2 { font-size: 16px; margin: 24px 0 8px; }
        .strip { display: flex; gap: 8px; overflow-x: auto; }
        figure { margin: 0; flex: 0 0 auto; }
        img { height: 260px; display: block; }
        figcaption, .meta, .note { color: var(--muted); font-size: 12px; margin: 4px 0; }
        </style></head><body><h1>Auto sheets</h1>\(body)</body></html>
        """
    }
}

/// Data for fitting A1 offline: per owner's edit, the measurements (`AutoAdjust.Stats`) over a
/// grid of exposures, with Highlights/Shadows at 0 and at the owner's, plus the owner's values
/// and the frame's range. Writes `build/auto-data/fit-data.json`. Needs FUJIDROP_SAMPLES=1.
final class AutoFitDataTests: XCTestCase {
    func testDumpFitData() throws {
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits and FUJIDROP_SAMPLES=1.") }
        var rows: [[String: Any]] = []
        func json(_ s: AutoAdjust.Stats) -> [String: Any] {
            ["skin": s.skin]
        }
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let owner = try XCTUnwrap(AutoReference.edit(for: url))
            let scene = try AutoAdjust.Scene(source, settings: owner)
            var grid: [[String: Any]] = []
            for e in stride(from: -1.5, through: 2.5, by: 0.25) {
                var plain = AutoAdjust.Values(); plain.exposure = e; (plain.temperature, plain.tint) = (owner.temperature, owner.tint)
                var styled = AutoAdjust.Values(owner); styled.exposure = e
                grid.append(["exposure": e, "plain": json(scene.stats(plain)), "owners": json(scene.stats(styled))])
            }
            rows.append(["sample": url.deletingPathExtension().lastPathComponent, "dr": source.dynamicRangeStops,
                         "iso": source.iso ?? 0, "blackStops": scene.analysis.blackStops,
                         "bias": source.exposureCompensation,
                         "owner": ["exposure": owner.exposure, "highlights": owner.highlights, "shadows": owner.shadows,
                                   "shadowsLocal": owner.effectiveShadowsLocal, "highlightsLocal": owner.effectiveHighlightsLocal],
                         "ownersPicture": json(scene.stats(AutoAdjust.Values(owner))), "grid": grid])
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
            .write(to: try AutoReference.dataFile("fit-data.json"))
    }
}
