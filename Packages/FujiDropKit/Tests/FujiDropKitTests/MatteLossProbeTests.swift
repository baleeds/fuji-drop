import CoreImage
import ImageIO
import XCTest
@testable import FujiDropKit

/// Probe: how much of a smart selection survives matting. FUJIDROP_ONLY names the photo
/// (DSCF3466 by default); FUJIDROP_TAPS lists taps "x,y;x,y" (normalized, top-left). Writes the
/// picture, and each selection and matte tinted over it, to build/smart-select/probe/.
final class MatteLossProbeTests: XCTestCase {
    func testMatteKeepsTheSelection() async throws {
        guard #available(macOS 27, *) else { throw XCTSkip("macOS 27") }
        let env = ProcessInfo.processInfo.environment
        let name = env["FUJIDROP_ONLY"] ?? "DSCF3466"
        let rafs = try AutoReference.rafsUnderFolder()
        let url = try XCTUnwrap(rafs.first { $0.deletingPathExtension().lastPathComponent == name }, name)
        try await SmartSelector.prepare()
        let source = try EditRenderer.Source(url: url)
        let picture = try PhotoReading(reference: source).picture
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/smart-select/probe")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pic = CIImage(cgImage: picture)
        try write(pic, to: out.appendingPathComponent("\(name).jpg"))
        let taps: [CGPoint] = (env["FUJIDROP_TAPS"] ?? "").split(separator: ";").compactMap {
            let v = $0.split(separator: ",").compactMap { Double($0) }
            return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
        }
        let selector = SmartSelector(picture: picture)
        for tap in taps {
            guard let plane = try await selector.select(MaskSelected().adding(.init(tap))) else { continue }
            let a = mean(plane.image)
            let drawn = DrawnMasks()
            guard let file = drawn.keep(plane)?.file else { print("PROBE \(tap): nothing selected"); continue }
            let m = try MaskSelected.matted(file, source: source, drawn: drawn)
            let matted = m.map { EditRenderer.enlarged($0.image, guide: plane.image) }
            let b = matted.map(mean) ?? -1
            print(String(format: "PROBE %@ (%.3f, %.3f): selected %.2f%%, matted %.2f%%", name, tap.x, tap.y, 100 * a, 100 * b))
            let label = String(format: "%@-%.3f-%.3f", name, tap.x, tap.y)
            try write(tinted(pic, plane.image), to: out.appendingPathComponent("\(label)-selected.jpg"))
            if let matted { try write(tinted(pic, matted), to: out.appendingPathComponent("\(label)-matted.jpg")) }
        }
    }

    private func tinted(_ pic: CIImage, _ m: CIImage) -> CIImage {
        CIImage(color: CIColor(red: 1, green: 0.2, blue: 0.6)).cropped(to: pic.extent)
            .applyingFilter("CIBlendWithRedMask", parameters: [kCIInputBackgroundImageKey: pic, kCIInputMaskImageKey: m])
    }

    private func write(_ image: CIImage, to url: URL) throws {
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: SRGB.space))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func mean(_ m: CIImage) -> Double {
        let e = m.extent
        let avg = m.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: e)])
        return Double(EditRenderer.rgbaFloats(avg, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), colorSpace: nil)[0])
    }
}
