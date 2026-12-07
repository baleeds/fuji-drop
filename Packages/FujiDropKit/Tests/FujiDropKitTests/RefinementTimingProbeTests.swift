import CoreImage
import XCTest
@testable import FujiDropKit

/// Temporary: what a refinement costs, per mask: `FUJIDROP_TEST_RAF`, `FUJIDROP_EDGE_REGION` (sky),
/// `FUJIDROP_EDGE_METHODS` (as EdgeBlendProbeTests). Each method: the mask alone, then a full render
/// with it, at preview size (2048) and full size, read back to memory.
final class RefinementTimingProbeTests: XCTestCase {
    func testTiming() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["FUJIDROP_TEST_RAF"] else { throw XCTSkip("Set FUJIDROP_TEST_RAF.") }
        let region = MaskRegion(rawValue: env["FUJIDROP_EDGE_REGION"] ?? "sky")!
        let source = try EditRenderer.Source(url: URL(fileURLWithPath: path))
        let start = EditSettings.unedited(source)
        let masks = try EditMasks.measure(source, baseExposure: start.baseExposure)
        var s = start
        s[region].exposure = -2
        defer { (EdgeBlend.probe, EdgeBlend.probeDecontaminate) = ([:], nil) }
        func readBack(_ image: CIImage) {
            let e = image.extent.integral
            var px = [UInt8](repeating: 0, count: Int(e.width) * Int(e.height) * 4)
            EditRenderer.context.render(image, toBitmap: &px, rowBytes: Int(e.width) * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
        }
        for spec in (env["FUJIDROP_EDGE_METHODS"] ?? "current").split(separator: ";").map(String.init) {
            let clean = spec.hasSuffix("+clean"), name = clean ? String(spec.dropLast(6)) : spec
            let method = try XCTUnwrap(EdgeBlendProbeTests.method(name))
            for scale in [source.scale(forLongEdge: 2048), 1.0] {
                let decoded = try EditRenderer.decodeLinear(source, settings: s, scale: scale).insertingIntermediate()
                readBack(decoded)
                (EdgeBlend.probe, EdgeBlend.probeDecontaminate) = ([region: method], clean)
                var t = Date()
                let r = EditRenderer.finishWithGuide(decoded, settings: s, masks: masks)
                let mask = try XCTUnwrap(EditRenderer.maskImage(region, masks: masks, guide: r.guide))
                readBack(mask)
                let maskTime = Date().timeIntervalSince(t)
                t = Date()
                readBack(EditRenderer.finish(decoded, settings: s, masks: masks))
                print(String(format: "TIMING %@ %@ (%.0f px): mask %.2f s, render with it %.2f s", spec, scale < 1 ? "preview" : "full",
                             max(decoded.extent.width, decoded.extent.height), maskTime, Date().timeIntervalSince(t)))
            }
        }
    }
}
