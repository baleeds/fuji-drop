import CoreImage
@testable import LightsmithKit
import XCTest

/// Drawing in bands (`EditRenderer.draw`, export when memory is short) gives the very pixels of
/// drawing whole, the right way up, through a blur that reaches past each band.
final class BandedDrawTests: XCTestCase {
    private func picture() -> CIImage {
        let rect = CGRect(x: 0, y: 0, width: 640, height: 1037)
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 300, y: 1037),
            "inputColor0": CIColor(red: 1, green: 0.2, blue: 0), "inputColor1": CIColor(red: 0, green: 0.3, blue: 1),
        ])!.outputImage!
        let spot = CIImage(color: .white).cropped(to: CGRect(x: 100, y: 900, width: 60, height: 60))
        return spot.composited(over: gradient)
            .clampedToExtent().applyingGaussianBlur(sigma: 40).cropped(to: rect)
    }

    private func drawn(_ image: CIImage, bands: Int?, format: CIFormat, bytesPerPixel: Int) -> [UInt8] {
        let e = image.extent.integral
        let rowBytes = Int(e.width) * bytesPerPixel
        var out = [UInt8](repeating: 0, count: rowBytes * Int(e.height))
        EditRenderer.$forcedBands.withValue(bands) {
            out.withUnsafeMutableBytes {
                EditRenderer.draw(image, toBitmap: $0.baseAddress!, rowBytes: rowBytes, bounds: e, format: format,
                                  colorSpace: EditRenderer.displayP3)
            }
        }
        return out
    }

    func testBandsDrawTheSamePixels() {
        let image = picture()
        for (format, bpp) in [(CIFormat.RGBA8, 4), (.RGBAh, 8)] {
            let whole = drawn(image, bands: nil, format: format, bytesPerPixel: bpp)
            for bands in [2, 3, 7] {
                XCTAssertEqual(drawn(image, bands: bands, format: format, bytesPerPixel: bpp), whole,
                               "\(bands) bands, format \(format)")
            }
        }
    }

    func testHeldInBandsIsTheSame() throws {
        let image = picture()
        let whole = try XCTUnwrap(EditRenderer.cgImage(AutoAdjust.Scene.held(image), rect: image.extent))
        let banded = try XCTUnwrap(EditRenderer.$forcedBands.withValue(5) {
            EditRenderer.cgImage(AutoAdjust.Scene.held(image), rect: image.extent)
        })
        XCTAssertEqual(whole.dataProvider?.data as Data?, banded.dataProvider?.data as Data?)
    }

    /// A full-size render of a layered edit with Face Enhance, its decode, maps, held picture and
    /// final draw all in bands, against all whole. Needs LIGHTSMITH_TEST_RAF (or LIGHTSMITH_SAMPLES=1).
    func testLayeredExportInBandsIsTheSame() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF or LIGHTSMITH_SAMPLES=1.") }
        let source = try EditRenderer.Source(url: url)
        let masks = try PhotoReading(reference: source).masks
        var s = EditSettings.unedited(source)
        s[.sky] = .init(exposure: -0.5, highlights: -0.3)
        s[.subject] = .init(exposure: 0.2, clarity: 0.2)
        s.layers.append(Mask(id: UUID(), mask: AutoMaskRef(.sky), inverted: true, adjustments: .init(texture: 0.3)))
        s.faceSkin = 0.4
        let analysis = try EditAnalysis.analyze(source, settings: s)
        func export(bands: Int?) throws -> Data? {
            try EditRenderer.$forcedBands.withValue(bands) {
                try autoreleasepool {
                    let image = try EditRenderer.render(source, settings: s, analysis: analysis, masks: masks)
                    return EditRenderer.cgImage(image, rect: image.extent)?.dataProvider?.data as Data?
                }
            }
        }
        let whole = try XCTUnwrap(export(bands: nil))
        let banded = try XCTUnwrap(export(bands: 4))
        XCTAssertEqual(whole.count, banded.count)
        XCTAssert(whole == banded, "banded export differs from whole")
    }
}
