import CoreImage
import Foundation
@testable import LightsmithKit
import XCTest

/// Auto's straightening (`AutoUpright`) on the photos `HorizonProbeTests` reads (each name's newest
/// edit in `samples/edits` or `samples/auto-export-*`): Auto as it runs in the editor, with the
/// edit's Straighten cleared, against the owner's Straighten. For each photo it turns, Auto without
/// and with it, 900 px, in `build/upright-sheets/index.html`.
final class AutoUprightDataTests: XCTestCase {
    static let sheets = FilmPathProbeTests.repoRoot.appendingPathComponent("build/upright-sheets", isDirectory: true)

    func testAutoUprightOnTheSamples() throws {
        guard ProcessInfo.processInfo.environment["LIGHTSMITH_SAMPLES"] == "1" else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.") }
        let photos = try AutoReference.newestEdits()
        guard !photos.isEmpty else { throw XCTSkip("No samples with edits.") }
        try? FileManager.default.removeItem(at: Self.sheets)
        try FileManager.default.createDirectory(at: Self.sheets, withIntermediateDirectories: true)
        let names = photos.keys.sorted()
        let rows = try AutoReference.eachPhoto(names.map { photos[$0]!.raf }) { raf -> (String, String, Bool) in
            let name = raf.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: raf)
            let masks = try EditMasks.measure(source)
            let solved = try AutoAdjust.solve(source, settings: .unedited(source))
            let with = solved.withRegions(masks)
            let note = with.notes.first { $0.hasPrefix("lines:") } ?? "lines: –"
            let line = String(format: "%@ owner %+.2f · ", name, photos[name]!.edit.straighten) + note
            let turned = with.settings.straighten != 0 || with.settings.vertical != 0
            if turned {
                for (file, s) in [("\(name)-auto.jpg", solved.withRegions(masks, upright: false).settings), ("\(name)-upright.jpg", with.settings)] {
                    let picture = try EditRenderer.render(source, settings: s, scale: source.scale(forLongEdge: 900), masks: masks)
                    let cg = try XCTUnwrap(EditRenderer.context.createCGImage(picture, from: picture.extent, format: .RGBA8, colorSpace: SRGB.space))
                    try AutoSheetTests.write(cg, to: Self.sheets.appendingPathComponent(file))
                }
            }
            return (name, line, turned)
        }
        var body = ""
        for (name, line, turned) in rows {
            print("UPRIGHT " + line)
            guard turned else { continue }
            body += "<section><h2>\(AutoReference.esc(name))</h2><div class=meta>\(AutoReference.esc(line))</div><div class=strip>"
            for (file, label) in [("\(name)-auto.jpg", "Auto without"), ("\(name)-upright.jpg", "Auto straightened")] {
                body += "<figure><img loading=lazy src=\"\(file)\"><figcaption>\(label)</figcaption></figure>"
            }
            body += "</div></section>"
        }
        try AutoReference.page(title: "Auto straightened", body: body)
            .write(to: Self.sheets.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
    }
}
