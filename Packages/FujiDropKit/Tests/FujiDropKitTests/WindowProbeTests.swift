import CoreImage
import XCTest
@testable import FujiDropKit

/// Windows: renders a photo unedited, with Auto but its Windows mask left at zero, with Auto but
/// the windows' white balance at zero, with Auto as it is, and with the windows' white balance
/// all the way; plus the Windows mask, and prints Auto's notes.
/// `FUJIDROP_TEST_RAF`: the photo. `FUJIDROP_TEST_OUT`: the folder.
final class WindowProbeTests: XCTestCase {
    func testWindows() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["FUJIDROP_TEST_RAF"], let out = env["FUJIDROP_TEST_OUT"] else {
            throw XCTSkip("Set FUJIDROP_TEST_RAF and FUJIDROP_TEST_OUT.")
        }
        let folder = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: path)
        let name = url.deletingPathExtension().lastPathComponent

        let source = try EditRenderer.Source(url: url)
        let start = EditSettings.unedited(source)
        let masks = try EditMasks.measure(source, baseExposure: start.baseExposure)
        let result = try AutoAdjust.solve(source, settings: start).withRegions(masks)
        let auto = result.settings
        print("WINPROBE \(name): \(SceneClassifier.describe(masks.classes)) windows coverage \(masks.coverage(.windows) ?? -1)")
        for n in result.notes { print("WINPROBE note: \(n)") }

        var noWindows = auto, noBalance = auto, fullBalance = auto
        noWindows.windows = start.windows
        (noBalance.windows.temperature, noBalance.windows.tint) = (0, 0)
        let share = AutoWindowBalanceTuning.share
        (fullBalance.windows.temperature, fullBalance.windows.tint) = (auto.windows.temperature / share, auto.windows.tint / share)
        for (label, s) in [("unedited", start), ("auto-nowin", noWindows), ("auto-nobal", noBalance), ("auto", auto), ("auto-full", fullBalance)] {
            let decoded = try EditRenderer.decodeLinear(source, settings: s)
            let r = EditRenderer.finishWithGuide(decoded, settings: s, masks: masks)
            try writeJPEG(EditRenderer.geometry(r.picture, settings: s), to: folder.appendingPathComponent("\(name)-\(label).jpg"))
            if label == "auto", let mask = EditRenderer.maskImage(.windows, masks: masks, guide: r.guide) {
                try writeJPEG(mask.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)]),
                              to: folder.appendingPathComponent("\(name)-mask.jpg"))
            }
        }
    }

    private func writeJPEG(_ image: CIImage, to url: URL) throws {
        let e = image.extent, k = 1600 / max(e.width, e.height)
        let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).scaledBy(x: k, y: k))
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(small, from: small.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
        let d = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(d, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(d))
    }
}
