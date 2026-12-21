import Foundation
import XCTest
@testable import LightsmithKit

/// Before/after pictures for the website (`site/`): for each photo in `samples/edits/` named in
/// LIGHTSMITH_ONLY (comma-separated stems), writes into `build/site-sheets/<stem>/` at 1600 px
/// the camera's JPEG, Auto on the photo as it opens, and the owner's edit when there is one.
/// Needs LIGHTSMITH_SAMPLES=1; skipped otherwise (and on CI).
final class WebsiteSheetTests: XCTestCase {
    static let longEdge = 1600.0

    func testWebsitePictures() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_SAMPLES"] == "1", let only = env["LIGHTSMITH_ONLY"] else {
            throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 and LIGHTSMITH_ONLY.")
        }
        let names = Set(only.split(separator: ",").map(String.init))
        let urls = AutoReference.rafs.filter { names.contains($0.deletingPathExtension().lastPathComponent) }
        XCTAssertFalse(urls.isEmpty)
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/site-sheets", isDirectory: true)

        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let folder = out.appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let scale = source.scale(forLongEdge: Self.longEdge)
            if let camera = ImageLoading.embeddedJPEG(inRAW: url, maxPixelSize: Int(Self.longEdge)) {
                try AutoSheetTests.write(camera, to: folder.appendingPathComponent("camera.jpg"))
            }
            let masks = try EditMasks.measure(source)
            func render(_ s: EditSettings, _ name: String) throws {
                let analysis = EditAnalysis.isNeeded(for: s) ? try EditAnalysis.analyze(source, settings: s) : nil
                let image = try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
                let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                                         colorSpace: SRGB.space))
                try AutoSheetTests.write(cg, to: folder.appendingPathComponent("\(name).jpg"))
            }
            let opened = EditSettings.unedited(source)
            try render(try AutoAdjust.solve(source, settings: opened).withRegions(masks).settings, "auto")
            if let owner = AutoReference.edit(for: url) { try render(owner, "owner") }
        }
    }

    /// The bracket merge for the website: merges `samples/bracket/glacier/` as the app does
    /// (`MergePipeline`), then writes into `build/site-sheets/glacier/` at 1600 px the reference
    /// frame's camera JPEG (`camera`) and Auto on the merged DNG as it opens (`auto`).
    /// Needs LIGHTSMITH_SAMPLES=1; skipped otherwise.
    func testWebsiteMerge() throws {
        guard ProcessInfo.processInfo.environment["LIGHTSMITH_SAMPLES"] == "1" else {
            throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.")
        }
        let root = FilmPathProbeTests.repoRoot
        let group = root.appendingPathComponent("samples/bracket/glacier", isDirectory: true)
        let raws = try FileManager.default.contentsOfDirectory(at: group, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.uppercased() == "RAF" }.sorted { $0.path < $1.path }
        XCTAssertGreaterThanOrEqual(raws.count, 2)
        let out = root.appendingPathComponent("build/site-sheets/glacier", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let exposures = raws.compactMap { Exposure(contentsOf: $0) }
        let reference = exposures.count == raws.count ? BracketFinder.referenceIndex(exposures) : 0
        // Each frame's embedded JPEG, as the app hands the merge its previews.
        let previews: [URL?] = try raws.map { raw in
            guard let jpeg = ImageLoading.embeddedJPEG(inRAW: raw, maxPixelSize: 1920) else { return nil }
            let file = out.appendingPathComponent(raw.deletingPathExtension().lastPathComponent + "-preview.jpg")
            try AutoSheetTests.write(jpeg, to: file)
            return file
        }
        let camera = try XCTUnwrap(ImageLoading.embeddedJPEG(inRAW: raws[reference], maxPixelSize: Int(Self.longEdge)))
        try AutoSheetTests.write(camera, to: out.appendingPathComponent("camera.jpg"))

        let merged = try MergePipeline.run(raws: raws, reference: reference, previews: previews,
                                           name: "merged", into: out)
        let source = try EditRenderer.Source(url: merged.dng)
        let masks = try EditMasks.measure(source)
        let settings = try AutoAdjust.solve(source, settings: EditSettings.unedited(source)).withRegions(masks).settings
        let analysis = EditAnalysis.isNeeded(for: settings) ? try EditAnalysis.analyze(source, settings: settings) : nil
        let image = try EditRenderer.render(source, settings: settings, scale: source.scale(forLongEdge: Self.longEdge),
                                            analysis: analysis, masks: masks)
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                                 colorSpace: SRGB.space))
        try AutoSheetTests.write(cg, to: out.appendingPathComponent("auto.jpg"))
    }

    /// Face Enhance for the website: for each photo named in LIGHTSMITH_PORTRAIT (comma-separated
    /// stems in `samples/edits/`, or absolute paths to raw files elsewhere), writes into
    /// `build/site-sheets/<stem>/` at full size (for close crops) the owner's edit (Auto where
    /// there's none) with Face Enhance off (`face-off`), with Auto's face values (`face-auto`),
    /// and stronger (`face-strong`).
    func testWebsitePortraits() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_SAMPLES"] == "1", let only = env["LIGHTSMITH_PORTRAIT"] else {
            throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 and LIGHTSMITH_PORTRAIT.")
        }
        let items = only.split(separator: ",").map(String.init)
        let names = Set(items.filter { !$0.hasPrefix("/") })
        let urls = AutoReference.rafs.filter { names.contains($0.deletingPathExtension().lastPathComponent) }
            + items.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
        XCTAssertFalse(urls.isEmpty)
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/site-sheets", isDirectory: true)

        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let owner = try AutoReference.edit(for: url)
                ?? AutoAdjust.solve(source, settings: EditSettings.unedited(source)).settings
            let folder = out.appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let scale = 1.0
            let masks = try EditMasks.measure(source)
            func render(_ s: EditSettings, _ name: String) throws {
                let analysis = EditAnalysis.isNeeded(for: s) ? try EditAnalysis.analyze(source, settings: s) : nil
                let image = try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
                let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                                         colorSpace: SRGB.space))
                try AutoSheetTests.write(cg, to: folder.appendingPathComponent("\(name).jpg"))
            }
            var off = owner
            off.clearFaceEnhance()
            off.portraitPeople = []
            try render(off, "face-off")
            var auto = off
            let t = AutoRegionTuning.self
            (auto.faceSkin, auto.faceBlemishes, auto.faceEyes, auto.faceTeeth, auto.faceLips) =
                (t.faceSkin, t.faceBlemishes, t.faceEyes, t.faceTeeth, t.faceLips)
            (auto.faceBrowShadow, auto.faceUnderEyes) = (t.faceBrowShadow, t.faceUnderEyes)
            try render(auto, "face-auto")
            var strong = auto
            (strong.faceSkin, strong.faceBlemishes, strong.faceUnderEyes) = (0.5, 0.8, 0.6)
            try render(strong, "face-strong")
        }
    }
}
