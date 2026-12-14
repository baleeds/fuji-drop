@testable import LightsmithKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// The export sheet's file settings: size (never up), format, and location kept or left out.
final class ExportRenderTests: XCTestCase {
    var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("ExportRenderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testJPEGAtALongEdgeWithoutLocation() throws {
        let out = temp.appendingPathComponent("a.jpg")
        try EditRenderer.writeExport(image(600, 400), metadataFrom: try metadataSource(), to: out,
                                     format: .jpeg, quality: 0.8, longEdge: 300, keepLocation: false)
        let info = try read(out)
        XCTAssertEqual(info.type, UTType.jpeg.identifier)
        XCTAssertEqual(info.size, CGSize(width: 300, height: 200))
        XCTAssertNil(info.gps)
        XCTAssertEqual(info.exifSize, CGSize(width: 300, height: 200))
        XCTAssertEqual(info.camera, "X-T1", "the rest of the metadata stays")
    }

    func testHEICKeepsLocationWhenAsked() throws {
        let out = temp.appendingPathComponent("a.heic")
        try EditRenderer.writeExport(image(400, 600), metadataFrom: try metadataSource(), to: out,
                                     format: .heic, quality: 0.9, longEdge: 300, keepLocation: true)
        let info = try read(out)
        XCTAssertEqual(info.type, UTType.heic.identifier)
        XCTAssertEqual(info.size, CGSize(width: 200, height: 300))
        XCTAssertNotNil(info.gps)
    }

    func testNeverScaledUp() throws {
        let out = temp.appendingPathComponent("b.jpg")
        try EditRenderer.writeExport(image(600, 400), metadataFrom: try metadataSource(), to: out,
                                     format: .jpeg, quality: 0.9, longEdge: 4096)
        XCTAssertEqual(try read(out).size, CGSize(width: 600, height: 400))
    }

    func testPresetIsRememberedPerDevice() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ExportRenderTests-\(UUID().uuidString)"))
        XCTAssertEqual(ExportPreset.lastUsed(in: defaults), .standard)
        let preset = ExportPreset(longEdge: 2048, format: .heic, quality: .standard, includeRAW: true, includeLocation: false)
        preset.remember(in: defaults)
        XCTAssertEqual(ExportPreset.lastUsed(in: defaults), preset)
        XCTAssertEqual(preset.fileExtension, "heic")
        XCTAssertEqual(preset.compression, 0.75)
        XCTAssertEqual(ExportPreset.standard.compression, 0.92)
    }

    // MARK: Helpers

    func image(_ w: Int, _ h: Int) -> CIImage {
        CIImage(color: CIColor(red: 0.6, green: 0.4, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    /// A small JPEG with a camera and a location, standing in for the RAF's metadata.
    func metadataSource() throws -> URL {
        let url = temp.appendingPathComponent("source.jpg")
        let cg = try XCTUnwrap(CIContext().createCGImage(image(8, 8), from: CGRect(x: 0, y: 0, width: 8, height: 8)))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "X-T1"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 51.5, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 0.1, kCGImagePropertyGPSLongitudeRef: "W"],
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    struct Info {
        var type: String?
        var size: CGSize
        var exifSize: CGSize?
        var gps: [CFString: Any]?
        var camera: String?
    }

    func read(_ url: URL) throws -> Info {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let p = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let ew = (exif?[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.doubleValue
        let eh = (exif?[kCGImagePropertyExifPixelYDimension] as? NSNumber)?.doubleValue
        return Info(type: CGImageSourceGetType(source) as String?, size: CGSize(width: w, height: h),
                    exifSize: ew.flatMap { w in eh.map { CGSize(width: w, height: $0) } },
                    gps: p[kCGImagePropertyGPSDictionary] as? [CFString: Any],
                    camera: (p[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String)
    }
}
