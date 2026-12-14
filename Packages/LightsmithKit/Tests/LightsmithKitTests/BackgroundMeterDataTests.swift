import CoreImage
import Foundation
@testable import LightsmithKit
import XCTest

/// The Subject and the Background metered apart, as the sky and the land are (`AutoSky`): what's
/// needed to see whether a background much brighter than its subject (people in shade before a
/// sunny field, DSCF4840) stands out from the rest. For every photo with a Subject:
///
/// - the meter on the Subject's cells (Auto's, `Scene.meter`) and on the rest (one minus the
///   Subject's weight), stops from mid-grey; the background's gap over the subject, and its
///   bright part's (its 75th and 90th percentile cells; its share over 2 stops above);
/// - the Subject's and the Background's luma (median and 90th percentile, 0–100) in Auto's
///   picture today;
/// - faces, how much of the Subject is people, the light class, and the owner's Exposure and
///   Background Exposure where there's an edit.
///
/// And Auto with the background pulled (`AutoBackground`) beside today's, against the pulls the
/// owner gave (`ownerPulls`), with both pictures, 900 px, for each photo it changes in
/// `build/background-sheets/index.html`.
///
/// Writes `build/auto-data/background-data.json`. Photos as `AutoSkyDataTests`'s.
final class BackgroundMeterDataTests: XCTestCase {
    /// The Background Exposure and Highlights (×100) the owner set by hand (Dec 9; told, not exported).
    static let ownerPulls: [String: (exposure: Double, highlights: Double)] = [
        "DSCF4840": (-1.0, -26), "DSCF3213": (-0.7, -22), "DSCF0267": (-0.8, -30), "DSCF3628": (-0.4, -20),
    ]
    static let sheets = FilmPathProbeTests.repoRoot.appendingPathComponent("build/background-sheets", isDirectory: true)

    func testDumpBackgroundData() throws {
        var urls = try AutoReference.dataRAFs()
        // The same photo in samples, samples/edits and an export: once, the first found (its name
        // and size). Fuji's numbers repeat across cards: a second, different DSCF0547 is "DSCF0547-2".
        var copies = Set<String>(), seenNames: [String: Int] = [:], labels: [URL: String] = [:]
        urls = urls.filter { url in
            let name = url.deletingPathExtension().lastPathComponent
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard copies.insert("\(name) \(size)").inserted else { return false }
            seenNames[name, default: 0] += 1
            labels[url] = seenNames[name]! == 1 ? name : "\(name)-\(seenNames[name]!)"
            return true
        }
        try? FileManager.default.removeItem(at: Self.sheets)
        try FileManager.default.createDirectory(at: Self.sheets, withIntermediateDirectories: true)
        let rows = try AutoReference.eachPhoto(urls) { try Self.row(for: $0, label: labels[$0]!) }.compactMap { $0 }
            .sorted { ($0["p75Gap"] as! Double) > ($1["p75Gap"] as! Double) }
        let json = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: try AutoReference.dataFile("background-data.json"))

        print("Background data: \(rows.count) of \(urls.count) photos with a Subject; build/auto-data/background-data.json")
        print("photo      light          snow faces person  subj%   gap   p75gap p90gap sunlit  subj p50/p90   bg p50/p90   exposure auto / owner   bg exp owner")
        for r in rows {
            let l = r["luma"] as! [String: Double], e = r["exposure"] as! [String: Double]
            print(String(format: "%-10@ %-14@ %.2f %3d   %5@  %4.0f  %+5.2f  %+5.2f  %+5.2f  %4.0f%%   %3.0f / %3.0f      %3.0f / %3.0f     %+5.2f / %@          %@",
                         r["photo"] as! String, r["light"] as! String, r["snow"] as! Double, r["faces"] as! Int,
                         (r["person"] as? Double).map { String(format: "%3.0f%%", $0 * 100) } ?? "  –",
                         (r["subject"] as! Double) * 100, r["gap"] as! Double, r["p75Gap"] as! Double, r["p90Gap"] as! Double,
                         (r["sunlit"] as! Double) * 100,
                         l["subjectP50"]!, l["subjectP90"]!, l["backgroundP50"]!, l["backgroundP90"]!,
                         e["auto"]!, e["owner"].map { String(format: "%+5.2f", $0) } ?? "  –  ",
                         (r["ownerBackground"] as? Double).map { String(format: "%+.2f", $0) } ?? "–"))
        }
        print("\nThe pull: photos it changes, Background Exposure / Highlights")
        var body = ""
        for r in rows {
            guard let pulled = r["pulled"] as? [String: Double] else { continue }
            let name = r["photo"] as! String
            let owner = Self.ownerPulls[name].map { String(format: "%+.2f / %+.0f", $0.exposure, $0.highlights) } ?? "–"
            let line = String(format: "%@: gap %+.2f, indoor %.2f · today %+.2f · pulled %+.2f / %+.0f, choke %+.0f · owner %@",
                              name, r["p75Gap"] as! Double, r["indoor"] as! Double, pulled["today"]!, pulled["exposure"]!,
                              pulled["highlights"]! * 100, pulled["choke"]! * 100, owner)
            print(line)
            body += "<section><h2>\(AutoReference.esc(name))</h2><div class=meta>\(AutoReference.esc(line))</div><div class=strip>"
            for (file, label) in [("\(name)-today.jpg", "Auto today"), ("\(name)-pulled.jpg", "Background pulled")] {
                body += "<figure><img loading=lazy src=\"\(file)\"><figcaption>\(label)</figcaption></figure>"
            }
            body += "</div></section>"
        }
        try AutoReference.page(title: "Background pulled behind people", body: body)
            .write(to: Self.sheets.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print("Sheet: \(Self.sheets.path)/index.html")
    }

    /// `settings` rendered with `masks`, 900 px on the long edge, as `<sheets>/<name>.jpg`.
    static func write(_ source: EditRenderer.Source, _ settings: EditSettings, masks: EditMasks, name: String) throws {
        let picture = try EditRenderer.render(source, settings: settings, scale: source.scale(forLongEdge: 900), masks: masks)
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(picture, from: picture.extent, format: .RGBA8, colorSpace: SRGB.space))
        try AutoSheetTests.write(cg, to: sheets.appendingPathComponent("\(name).jpg"))
    }

    /// One photo's row, as `label`; nil without a Subject.
    static func row(for url: URL, label: String) throws -> [String: Any]? {
        let source = try EditRenderer.Source(url: url)
        let masks = try EditMasks.measure(source)
        guard masks.has(.subject) else { return nil }
        let opened = EditSettings.unedited(source)
        let solved = try AutoAdjust.solve(source, settings: opened)
        guard let scene = solved.scene else { return nil }
        let today = solved.withRegions(masks)
        let subject = scene.meter
        let backgroundWeights = scene.subjectWeights.map { 1 - $0 }, means = scene.lightGrid.means
        let background = AutoAdjust.Meter.read(scene.lightGrid, subject: backgroundWeights, compensation: source.exposureCompensation)
        // The background's bright part: its brighter cells (the pull's percentile, `Scene.backgroundGap`;
        // the 90th) over the subject's mean, and its share more than `sunlit` stops over it.
        let sunlit = 2.0
        let over = zip(means, backgroundWeights).filter { $0.0 - subject.mean > sunlit }.reduce(0) { $0 + $1.1 }
        let sunlitShare = over / max(backgroundWeights.reduce(0, +), 1e-6)
        let subjectPixels = scene.pixels(in: .subject, masks: masks), backgroundPixels = scene.pixels(in: .background, masks: masks)
        func luma(_ px: [Int], _ q: Double) -> Double {
            px.isEmpty ? 0 : scene.luma(today.values, edit: today.edit, masks: masks, at: px, percentile: q)
        }
        let lights = scene.classes.filter { AutoAdjust.SceneClass.lights.contains($0.key) }.sorted { $0.value > $1.value }
        var exposure = ["auto": today.values.exposure]
        var row: [String: Any] = [:]
        if let owner = AutoReference.edit(for: url) {
            exposure["owner"] = owner.exposure
            row["ownerBackground"] = owner[.background].exposure
            row["ownerSubject"] = owner[.subject].exposure
        }
        row.merge([
            "photo": label,
            "light": lights.first.map { String(format: "%@ %.2f", $0.key.rawValue, $0.value) } ?? "–",
            "faces": scene.faces.count,
            "snow": scene.classes[.snow] ?? 0,
            "subject": masks.coverage(.subject) ?? 0,
            "subjectMeter": ["mean": subject.mean, "brightEnd": subject.brightEnd, "found": subject.subject],
            "backgroundMeter": ["mean": background.mean, "brightEnd": background.brightEnd],
            "gap": background.mean - subject.mean,
            "p75Gap": scene.backgroundGap ?? 0,
            "p90Gap": weightedPercentile(means, backgroundWeights, 0.9) - subject.mean,
            "sunlit": sunlitShare,
            "brightGap": background.brightEnd - subject.mean,
            "luma": ["subjectP50": luma(subjectPixels, 0.5), "subjectP90": luma(subjectPixels, 0.9),
                     "backgroundP50": luma(backgroundPixels, 0.5), "backgroundP90": luma(backgroundPixels, 0.9)],
            "exposure": exposure,
        ]) { $1 }
        if let share = scene.subjectPersonShare(masks: masks) { row["person"] = share }
        row["indoor"] = scene.classes[.indoor] ?? 0
        // With the background pulled: where it changes anything, both pictures. (The region stage
        // again only where the gap reaches the pull.)
        guard scene.backgroundGap.flatMap({ AutoBackground.pull(gap: $0, indoor: scene.classes[.indoor] ?? 0) }) != nil
        else { return row }
        let pulled = solved.withRegions(masks, backgroundPull: true)
        if pulled.edit != today.edit {
            row["pulled"] = ["today": today.edit[.background].exposure, "exposure": pulled.edit[.background].exposure,
                             "highlights": pulled.edit[.background].highlights,
                             "choke": pulled.edit.layerIndex(.background).map { pulled.edit.layers[$0].steps.choke } ?? 0]
            row["notes"] = pulled.notes
            try write(source, today.settings, masks: masks, name: "\(label)-today")
            try write(source, pulled.settings, masks: masks, name: "\(label)-pulled")
        }
        return row
    }
}
