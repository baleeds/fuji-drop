import CoreImage
import XCTest
@testable import LightsmithKit

/// A sized export decodes at twice its size (`RecipeRender.decodeScale`), not the whole frame
/// scaled down at the end: the same size of picture, and close to what the whole frame gave.
/// Needs LIGHTSMITH_SAMPLES=1 (or LIGHTSMITH_TEST_RAF).
final class ExportScaleTests: XCTestCase {
    func testASizedExportMatchesTheWholeFrameScaledDown() throws {
        guard let raf = FilmPathProbeTests.rafs.first else { throw XCTSkip("no sample RAF") }
        let source = try EditRenderer.Source(url: raf)
        var settings = EditSettings.unedited(source)
        settings.crop = .init(x: 0.1, y: 0.15, width: 0.7, height: 0.6)
        let preset = ExportPreset(longEdge: 2048)
        let scale = RecipeRender.decodeScale(source, settings: settings, longEdge: 2048)
        XCTAssertLessThan(scale, 1)

        // LIGHTSMITH_EXPORT_OUT keeps the two pictures there, to look at.
        let kept = ProcessInfo.processInfo.environment["LIGHTSMITH_EXPORT_OUT"].map { URL(fileURLWithPath: $0) }
        let folder = kept ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { if kept == nil { try? FileManager.default.removeItem(at: folder) } }
        let sized = folder.appendingPathComponent("sized.jpg")
        let whole = folder.appendingPathComponent("whole.jpg")
        try RecipeRender.write(original: raf, settings: settings, to: sized, preset: preset)
        // As it was: the whole frame, scaled down when written.
        let image = try EditRenderer.render(source, settings: settings)
        try EditRenderer.writeExport(image, metadataFrom: raf, to: whole, format: preset.format,
                                     quality: preset.compression, longEdge: 2048)

        let a = try XCTUnwrap(CIImage(contentsOf: sized)), b = try XCTUnwrap(CIImage(contentsOf: whole))
        // The same size, give or take a pixel's rounding of the crop.
        XCTAssertEqual(a.extent.width, b.extent.width, accuracy: 1)
        XCTAssertEqual(a.extent.height, b.extent.height, accuracy: 1)
        XCTAssertEqual(max(a.extent.width, a.extent.height), 2048)
        // Mean difference over the picture, 0–1.
        let common = a.extent.intersection(b.extent)
        let diff = a.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: b])
            .applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: common)])
        var pixel = [Float](repeating: 0, count: 4)
        CIContext().render(diff, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBAf, colorSpace: nil)
        let mean = (pixel[0] + pixel[1] + pixel[2]) / 3
        print("export scale \(scale) on \(raf.lastPathComponent): mean difference \(mean)")
        XCTAssertLessThan(mean, 0.02)
    }
}
