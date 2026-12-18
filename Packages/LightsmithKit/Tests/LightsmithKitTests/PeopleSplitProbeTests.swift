#if canImport(Vision) && canImport(CoreML)
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import LightsmithKit

/// The split on real photos (tools/person-split's samples): each JPEG in `PEOPLE_SPLIT_SAMPLES`
/// measured as the editor does, and drawn to `PEOPLE_SPLIT_OUT` with each face's person in its
/// own colour (white: no face's). Skipped without them (the People split probe workflow sets them).
final class PeopleSplitProbeTests: XCTestCase {
    func testDrawsTheSplits() throws {
        let env = ProcessInfo.processInfo.environment
        guard let samples = env["PEOPLE_SPLIT_SAMPLES"], let out = env["PEOPLE_SPLIT_OUT"] else {
            throw XCTSkip("PEOPLE_SPLIT_SAMPLES and PEOPLE_SPLIT_OUT not set")
        }
        let outDir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: samples).filter { $0.hasSuffix(".jpg") }.sorted()
        for file in files {
            let url = URL(fileURLWithPath: samples).appendingPathComponent(file)
            guard let jpeg = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { continue }
            let scale = min(1, 1500 / max(jpeg.extent.width, jpeg.extent.height))
            let image = jpeg.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let picture = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(picture, from: picture.extent.integral, format: .RGBA8,
                                                                      colorSpace: SRGB.space))
            let start = Date()
            guard let people = try PeopleMask.measure(cg), let faces = try FaceParts.measure(cg) else {
                print("people split probe: \(file): no people or faces")
                continue
            }
            let measured = Date().timeIntervalSince(start)
            let found = try XCTUnwrap(people.found)
            let split = try XCTUnwrap(PeopleSplit.measure(picture: cg, person: people.person, faces: faces, found: found))
            print(String(format: "people split probe: %@: %d faces, %d poses, %d instances; people %.1f s, split %.1f s",
                         file, faces.faces.count, found.poses.count, found.instances.count, measured,
                         Date().timeIntervalSince(start) - measured))
            try draw(cg, person: people.person, split: split)
                .write(to: outDir.appendingPathComponent(file.replacingOccurrences(of: ".jpg", with: "-split.jpg")))
        }
    }

    /// The picture, dimmed, with each face's share of the people tinted its colour.
    private func draw(_ cg: CGImage, person: CIImage, split: PeopleSplit) throws -> Data {
        let w = cg.width, h = cg.height, n = w * h
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        func plane(_ image: CIImage) -> [Float] {
            let px = EditRenderer.rgbaFloats(image, bounds: rect, colorSpace: nil)
            return (0..<n).map { px[$0 * 4] }
        }
        let p = plane(person)
        let shares = split.shares.map(plane)
        let bytes = try XCTUnwrap(EditRenderer.rgba8Bytes(cg))
        let colors: [(Float, Float, Float)] = [(1, 0.2, 0.2), (0.2, 0.5, 1), (0.2, 0.9, 0.3), (1, 0.8, 0.1), (0.8, 0.3, 1),
                                               (0.1, 0.9, 0.9), (1, 0.5, 0.1), (0.6, 0.9, 0.2), (1, 0.4, 0.7), (0.4, 0.4, 1)]
        var out = [UInt8](repeating: 255, count: n * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x, o = y * cg.bytesPerRow + x * 4
                var tint: (Float, Float, Float) = (0, 0, 0), held: Float = 0
                for (k, s) in shares.enumerated() {
                    let c = colors[k % colors.count], v = s[i]
                    tint = (tint.0 + c.0 * v, tint.1 + c.1 * v, tint.2 + c.2 * v)
                    held += v
                }
                // What no face holds is white.
                let free = max(0, 1 - held)
                tint = (tint.0 + free, tint.1 + free, tint.2 + free)
                for (c, t) in [tint.0, tint.1, tint.2].enumerated() {
                    let base = Float(bytes[o + c]) / 255 * 0.45
                    out[i * 4 + c] = UInt8(min(255, (base * (1 - p[i] * 0.6) + t * p[i] * 0.6 * 0.9) * 255))
                }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(out) as CFData))
        let image = try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                          space: SRGB.space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
}
#endif
