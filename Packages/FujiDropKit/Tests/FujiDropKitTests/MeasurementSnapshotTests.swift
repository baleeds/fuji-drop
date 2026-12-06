#if canImport(CoreML)
import CoreImage
import ImageIO
import XCTest
@testable import FujiDropKit

/// Measurements as plain data (`MeasurementSnapshot.swift`): what a disk cache would keep comes
/// back rendering the same, and only for the decode, system and models it was measured with
/// (masks: the photo's reference decode, whatever the edit).
final class MeasurementSnapshotTests: XCTestCase {
    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try PropertyListDecoder().decode(T.self, from: PropertyListEncoder().encode(value))
    }

    private func maxLevels(_ a: CIImage, _ b: CIImage) throws -> Int {
        let x = try XCTUnwrap(EditRenderer.cgImage(a)), y = try XCTUnwrap(EditRenderer.cgImage(b))
        let p = Array(try XCTUnwrap(EditRenderer.rgba8Bytes(x))), q = Array(try XCTUnwrap(EditRenderer.rgba8Bytes(y)))
        XCTAssertEqual(p.count, q.count)
        return zip(p, q).map { abs(Int($0) - Int($1)) }.max() ?? .max
    }

    /// A saved analysis renders exactly as the measured one; another decode's settings refuse it.
    func testAnalysisComesBackExact() throws {
        let source = try ZoomedRenderTests.fixture(width: 1800, height: 1200)
        var s = EditSettings.unedited(source)
        s.dehaze = 0.5
        s.highlights = -0.6
        s.shadows = 0.4
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let restored = try XCTUnwrap(EditAnalysis(try roundTrip(try XCTUnwrap(analysis.snapshot))))
        XCTAssertTrue(restored.matches(s))

        let decoded = try EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: 1500))
        let a = EditRenderer.finish(decoded, settings: s, analysis: analysis, noiseISO: source.noiseISO)
        let b = EditRenderer.finish(decoded, settings: s, analysis: restored, noiseISO: source.noiseISO)
        XCTAssertEqual(try maxLevels(a, b), 0)

        var key = try XCTUnwrap(analysis.snapshot).key
        var other = s
        other.exposure += 0.5
        XCTAssertFalse(key.matches(other), "another decode")
        key.system = "Version 1.0"
        XCTAssertFalse(key.matches(s), "another system")
    }

    /// Saved masks (8-bit) come back within a level or two of the measured ones in a sky edit.
    func testMasksComeBack() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "scene-landscape", withExtension: "jpg", subdirectory: "Fixtures"))
        let jpeg = try XCTUnwrap(CIImage(contentsOf: url))
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(jpeg, from: jpeg.extent, format: .RGBA8, colorSpace: SRGB.space))
        var masks = EditMasks(people: nil, scene: try SceneMask.measure(cg), sceneError: nil)
        masks.subject = try SubjectMask.measure(cg)
        masks.classes = [.sun: 0.8, .snow: 0.7]
        let source = try ZoomedRenderTests.fixture(width: 1800, height: 1200)

        let snapshot = try roundTrip(try XCTUnwrap(masks.snapshot(of: source)))
        let restored = try XCTUnwrap(EditMasks(snapshot, of: source))
        XCTAssertEqual(restored.reference, ReferenceDecode.key(for: source))
        XCTAssertTrue(restored.has(.sky))
        XCTAssertEqual(restored.coverage(.sky), masks.coverage(.sky))
        XCTAssertEqual(restored.midtone(.sky), masks.midtone(.sky))
        XCTAssertEqual(restored.subject != nil, masks.subject != nil)
        XCTAssertEqual(restored.classes, masks.classes, "the Sky mask's and Auto's conditions")
        XCTAssertEqual(restored.scene?.maps[.sky]?.extent, masks.scene?.maps[.sky]?.extent)

        var s = EditSettings()
        s.sky.exposure = 1
        s.sky.saturation = 0.5
        if restored.subject != nil { s.subject.exposure = 0.5 }
        let picture = CIImage(cgImage: cg)
        let a = EditRenderer.finish(picture, settings: s, masks: masks)
        let b = EditRenderer.finish(picture, settings: s, masks: restored)
        XCTAssertLessThanOrEqual(try maxLevels(a, b), 2)

        var older = snapshot
        older.reference.version -= 1
        XCTAssertNil(EditMasks(older, of: source), "masks of another reference decode")
        var elsewhere = snapshot
        elsewhere.key.system = "Version 1.0"
        XCTAssertNil(EditMasks(elsewhere, of: source), "masks from another system")
    }

    func testAutoSolveAndClassesComeBack() throws {
        var values = AutoAdjust.Values()
        values.exposure = 0.4
        values.temperature = 5200
        let snapshot = AutoAdjust.SolveSnapshot(
            AutoAdjust.Result(values: values, notes: ["exposure +0.40"], edit: EditSettings(), scene: nil),
            decodedWith: EditSettings())
        let back = try roundTrip(snapshot)
        XCTAssertEqual(back, snapshot)
        XCTAssertEqual(back.settings(on: EditSettings()).exposure, 0.4)
        XCTAssertTrue(back.key.matches(EditSettings()))
    }
}
#endif
