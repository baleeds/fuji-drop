import CoreImage
import FujiDropKit
import XCTest

/// Stacks a real burst end to end. Set `FUJIDROP_TEST_BURST` to its RAF paths separated by
/// commas, the frame to keep first (and optionally `FUJIDROP_TEST_OUT` to keep the results,
/// then compare `BURST-stack.DNG` with the first RAF at 100 % in an editor); skipped otherwise.
final class StackPipelineTests: XCTestCase {
    func testStacksRealBurst() throws {
        guard let list = ProcessInfo.processInfo.environment["FUJIDROP_TEST_BURST"] else {
            throw XCTSkip("Set FUJIDROP_TEST_BURST to comma-separated RAF paths to run this test.")
        }
        let raws = list.split(separator: ",").map { URL(fileURLWithPath: String($0)) }
        let out = ProcessInfo.processInfo.environment["FUJIDROP_TEST_OUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        // The reference's embedded JPEG, as the app has it cached.
        let data = try Data(contentsOf: raws[0])
        let header = try XCTUnwrap(RAFHeader(data.prefix(RAFHeader.readLength)))
        let preview = out.appendingPathComponent("reference-preview.jpg")
        try data.subdata(in: header.jpegOffset..<header.jpegOffset + header.jpegLength).write(to: preview)

        let started = Date()
        let result = try StackPipeline.run(raws: raws, reference: 0, preview: preview, name: "BURST-stack", into: out) {
            print("Stack:", $0)
        }
        print(String(format: "Stack total %.1f s", Date().timeIntervalSince(started)))
        result.report.forEach { print("Stack report:", $0) }

        XCTAssertGreaterThanOrEqual(result.framesUsed, 2)
        let filter = try XCTUnwrap(CIRAWFilter(imageURL: result.dng))
        XCTAssertGreaterThan(filter.nativeSize.width, 4000)
        XCTAssertNotNil(filter.outputImage)
    }
}
