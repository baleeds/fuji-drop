#if canImport(CoreML)
import CoreImage
import CoreML
import ImageIO
import XCTest
@testable import FujiDropKit

/// Checks the converted Core ML model against PyTorch's output for the same photo
/// (Fixtures/scene-landscape.reference.json, written by tools/scene-segmentation/convert.py).
/// Catches conversion bugs such as swapped colour channels or wrong normalization.
final class SceneSegmenterTests: XCTestCase {
    private struct Reference: Decodable {
        let groups: [String]
        let coverage: [String: Float]
        let argmax: [[Int]]
    }

    /// Unbuffered, so the line survives if the process crashes right after.
    private func note(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    }

    private func photo() throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(try fixture("scene-landscape.jpg") as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func testInputSizeFollowsAspect() {
        XCTAssertTrue(SceneSegmenter.inputSize(for: 1920, 1280) == (768, 512))
        XCTAssertTrue(SceneSegmenter.inputSize(for: 1280, 1920) == (512, 768))
        XCTAssertTrue(SceneSegmenter.inputSize(for: 1000, 1000) == (512, 512))
    }

    func testMatchesPyTorchReference() async throws {
        let reference = try JSONDecoder().decode(
            Reference.self, from: Data(contentsOf: try fixture("scene-landscape.reference.json")))
        SceneSegmenter.trace = { [weak self] in self?.note("SceneSegmenter: " + $0) }
        note("SceneSegmenter: loading")
        let segmenter = try await SceneSegmenter.load(computeUnits: .cpuOnly)
        note(String(format: "SceneSegmenter: loaded in %.2f s; inputs %@", segmenter.loadSeconds,
                    segmenter.model.modelDescription.inputDescriptionsByName.description))
        XCTAssertEqual(segmenter.groups.map(\.rawValue), reference.groups)

        let image = try photo()
        note("SceneSegmenter: predicting (512 KB-stack thread, like the app's GCD queue)")
        let masks = try segmenter.segment(image)
        note("SceneSegmenter output grid \(masks.width)×\(masks.height), groups \(segmenter.groups.map(\.rawValue))")
        guard masks.height == reference.argmax.count, masks.width == reference.argmax.first?.count,
              segmenter.groups.allSatisfy({ masks.probabilities[$0]?.count == masks.width * masks.height })
        else {
            return XCTFail("grid \(masks.width)×\(masks.height) doesn't match reference "
                + "\(reference.argmax.first?.count ?? 0)×\(reference.argmax.count)")
        }

        let coverage = masks.coverage
        for (name, expected) in reference.coverage {
            let group = try XCTUnwrap(SceneGroup(rawValue: name))
            XCTAssertEqual(coverage[group] ?? -1, expected, accuracy: 0.02, "coverage of \(name)")
        }

        // Dominant group per cell must agree almost everywhere (fp16 vs fp32 differs at edges).
        var agree = 0
        for y in 0..<masks.height {
            for x in 0..<masks.width {
                let i = y * masks.width + x
                let probs = segmenter.groups.map { masks.probabilities[$0]![i] }
                let best = probs.indices.max { probs[$0] < probs[$1] }!
                let label = probs[best] > 1 - probs.reduce(0, +) ? best : -1
                if label == reference.argmax[y][x] { agree += 1 }
            }
        }
        let agreement = Double(agree) / Double(masks.width * masks.height)
        note(String(format: "SceneSegmenter parity: %.1f%% cells agree; sky %.3f (ref %.3f); load %.2f s",
                     agreement * 100, coverage[.sky] ?? -1, reference.coverage["sky"] ?? -1,
                     segmenter.loadSeconds))
        XCTAssertGreaterThan(agreement, 0.97)
    }

    func testRefinedMaskCoversThePhoto() async throws {
        let segmenter = try await SceneSegmenter.load(computeUnits: .cpuOnly)
        let image = try photo()
        let masks = try segmenter.segment(image)
        let guide = CIImage(cgImage: image)
        let refined = try XCTUnwrap(masks.refinedMask(.sky, guide: guide))
        XCTAssertEqual(refined.extent, guide.extent)

        // Top of the photo is sky, bottom is beach: check the rendered mask agrees.
        let context = CIContext()
        let rendered = try XCTUnwrap(context.createCGImage(refined, from: refined.extent))
        let data = try XCTUnwrap(rendered.dataProvider?.data) as Data
        func value(atRow row: Int) -> UInt8 {
            data[row * rendered.bytesPerRow + (rendered.width / 2) * (rendered.bitsPerPixel / 8)]
        }
        XCTAssertGreaterThan(value(atRow: 20), 200, "top row should be sky")
        XCTAssertLessThan(value(atRow: rendered.height - 20), 50, "bottom row should not be sky")
    }

    /// The portrait and square functions load and produce grids of the right size.
    func testOtherAspects() async throws {
        let segmenter = try await SceneSegmenter.load(computeUnits: .cpuOnly)
        let image = try photo()
        for (w, h, gw, gh) in [(512, 768, 128, 192), (600, 600, 128, 128)] {
            let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let masks = try segmenter.segment(try XCTUnwrap(context.makeImage()))
            XCTAssertEqual(masks.width, gw)
            XCTAssertEqual(masks.height, gh)
            note(String(format: "SceneSegmenter %d×%d: sky %.3f", w, h, masks.coverage[.sky] ?? -1))
        }
    }

    /// Prints timings for each compute unit option; on a CI VM only CPU is meaningful.
    func testTiming() async throws {
        let image = try photo()
        for (name, units) in [("cpuOnly", MLComputeUnits.cpuOnly), ("all", .all)] {
            let segmenter = try await SceneSegmenter.load(computeUnits: units)
            _ = try segmenter.segment(image) // warm-up
            var times: [Double] = []
            for _ in 0..<5 { times.append(try segmenter.segment(image).inferenceSeconds) }
            note(String(format: "SceneSegmenter %@: load %.2f s, median %.0f ms",
                         name, segmenter.loadSeconds, times.sorted()[2] * 1000))
        }
    }
}
#endif
