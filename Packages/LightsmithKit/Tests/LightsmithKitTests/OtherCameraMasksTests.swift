#if canImport(CoreML)
import CoreImage
@testable import LightsmithKit
import ImageIO
import XCTest

/// The Masks tool on RAWs that aren't the owner's X-T1 (an X-T4 sample from the web, say):
/// measured the way the editor measures them (`PhotoReading.masks`), each step checked so a
/// failure says where the masks went missing.
///
/// Set `LIGHTSMITH_MASK_RAFS` to RAW paths separated by commas; skipped otherwise. Optionally set
/// `LIGHTSMITH_MASK_EXPECT` to the regions each must have (`MaskRegion` raw values, e.g.
/// `greenery,person`). Public X-T4 RAFs: https://raw.pixls.us/data/Fujifilm/X-T4/
///
///     LIGHTSMITH_MASK_RAFS=~/Downloads/9228767335.raf swift test --filter OtherCameraMasksTests
final class OtherCameraMasksTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private var urls: [URL] {
        (env["LIGHTSMITH_MASK_RAFS"] ?? "").split(separator: ",")
            .map { URL(fileURLWithPath: (String($0).trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath) }
    }

    private var expected: [MaskRegion] {
        (env["LIGHTSMITH_MASK_EXPECT"] ?? "").split(separator: ",")
            .compactMap { MaskRegion(rawValue: String($0).trimmingCharacters(in: .whitespaces)) }
    }

    func testTheEditorFindsMasksOnEachRAW() throws {
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_MASK_RAFS to RAW paths (comma-separated).") }
        for url in urls {
            try check(url)
        }
    }

    private func check(_ url: URL) throws {
        let name = url.lastPathComponent
        let model = ImageLoading.properties(at: url)[kCGImagePropertyTIFFDictionary as String]
            .flatMap { ($0 as? [String: Any])?[kCGImagePropertyTIFFModel as String] as? String } ?? "unknown camera"

        // 1. Core Image decodes it, at the editor's size.
        let source: EditRenderer.Source
        do { source = try EditRenderer.Source(url: url) } catch {
            return XCTFail("\(name) (\(model)): Core Image can't decode it: \(error.localizedDescription)")
        }
        let opened = EditSettings.unedited(source)
        let reading = PhotoReading(source, baseExposure: opened.baseExposure)
        let picture = try reading.picture
        XCTAssertEqual(Double(max(picture.width, picture.height)), EditAnalysis.decodeLongEdge, accuracy: 2,
                       "\(name): the masks' decode isn't the editor's size")
        XCTAssertGreaterThan(meanLuma(picture), 0.01, "\(name): the masks' decode is black")

        // 2. The scene model's picture renders (not the dark fixed decode it falls back to).
        let input = SceneModelInput.make(source)
        XCTAssertNotNil(input, "\(name): the scene model's input didn't render")
        if let input { XCTAssertGreaterThan(meanLuma(input), 0.05, "\(name): the scene model's input is black") }

        // 3. The masks, as the editor asks for them.
        let masks = try reading.masks
        XCTAssertNil(masks.sceneError, "\(name): scene masks failed")
        XCTAssertNotNil(masks.scene, "\(name): no scene masks")
        let found = MaskRegion.allCases.filter { masks.has($0) }
        let cover = MaskRegion.allCases.compactMap { r in
            masks.coverage(r).map { String(format: "%@ %.0f%%%@", r.rawValue, $0 * 100, masks.has(r) ? "" : " (not offered)") }
        }.joined(separator: ", ")
        print("\(name) (\(model), \(Int(source.size.width))×\(Int(source.size.height))): \(cover); \(masks.timings)")

        XCTAssertFalse(found.isEmpty, "\(name) (\(model)): no masks offered (\(cover))")
        for region in expected {
            XCTAssertTrue(masks.has(region), "\(name) (\(model)): no \(region.rawValue) mask (\(cover))")
        }
    }

    /// Mean sRGB-encoded luma of an RGBA8 picture, every 8th pixel each way.
    private func meanLuma(_ image: CGImage) -> Double {
        guard let bytes = EditRenderer.rgba8Bytes(image) else { return 0 }
        var sum = 0.0, n = 0
        for y in stride(from: 0, to: image.height, by: 8) {
            for x in stride(from: 0, to: image.width, by: 8) {
                let o = y * image.bytesPerRow + x * 4
                sum += SRGB.luma(Double(bytes[o]) / 255, Double(bytes[o + 1]) / 255, Double(bytes[o + 2]) / 255)
                n += 1
            }
        }
        return sum / Double(max(n, 1))
    }
}

/// The scene masks on a photo held upright: the portrait function finds what the landscape one
/// does. (Many web samples are portrait; the owner's X-T1 shots are mostly landscape.)
final class PortraitSceneMaskTests: XCTestCase {
    func testSkyIsFoundInAPortraitFrame() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "scene-landscape", withExtension: "jpg", subdirectory: "Fixtures"))
        let image = try XCTUnwrap(CIImage(contentsOf: url))
        // Turned a quarter: the sky is now down the left side.
        let upright = image.oriented(.left)
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(upright, from: upright.extent, format: .RGBA8, colorSpace: SRGB.space))
        XCTAssertLessThan(cg.width, cg.height)

        let scene = try XCTUnwrap(SceneMask.measure(cg))
        XCTAssertEqual(scene.maps[.sky]?.extent.size, CGSize(width: 64, height: 96), "the portrait function's grid")
        XCTAssertTrue(scene.has(.sky), String(format: "sky %.2f", scene.coverage[.sky] ?? 0))
        XCTAssertEqual(scene.coverage[.sky] ?? 0, 0.40, accuracy: 0.08)
    }
}
#endif
