import CoreImage
import LightsmithKit
import XCTest

/// Merges a real bracket or burst end to end. Set `LIGHTSMITH_TEST_BRACKET` to its RAF paths
/// separated by commas (and optionally `LIGHTSMITH_TEST_OUT` to keep the results); skipped otherwise.
final class MergePipelineTests: XCTestCase {
    func testMergesRealBracket() throws {
        guard let list = ProcessInfo.processInfo.environment["LIGHTSMITH_TEST_BRACKET"] else {
            throw XCTSkip("Set LIGHTSMITH_TEST_BRACKET to comma-separated RAF paths to run this test.")
        }
        let raws = list.split(separator: ",").map { URL(fileURLWithPath: String($0)) }
        let out = ProcessInfo.processInfo.environment["LIGHTSMITH_TEST_OUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        // The camera's embedded JPEGs, as the app has them cached.
        let previews = try raws.map { raw -> URL? in
            let data = try Data(contentsOf: raw)
            guard let header = RAFHeader(data.prefix(RAFHeader.readLength)) else { return nil }
            let url = out.appendingPathComponent(raw.deletingPathExtension().lastPathComponent + "-preview.jpg")
            try data.subdata(in: header.jpegOffset..<header.jpegOffset + header.jpegLength).write(to: url)
            return url
        }

        let exposures = raws.compactMap { Exposure(contentsOf: $0) }
        let reference = exposures.count == raws.count ? BracketFinder.referenceIndex(exposures) : 0
        let started = Date()
        let result = try MergePipeline.run(raws: raws, reference: reference, previews: previews, name: "MERGED", into: out) { print("Merge:", $0) }
        print(String(format: "Merge total %.1f s", Date().timeIntervalSince(started)))
        result.report.forEach { print("Merge report:", $0) }

        print("Merge summary:", result.summary)
        let size = try FileManager.default.attributesOfItem(atPath: result.dng.path)[.size] as? Int ?? 0
        print("DNG \(size / 1_000_000) MB at \(result.dng.path)")
        XCTAssertGreaterThan(size, 1_000_000)
        // Apple's RAW engine (what Photos uses) reads it as a RAW.
        let filter = try XCTUnwrap(CIRAWFilter(imageURL: result.dng))
        XCTAssertGreaterThan(filter.nativeSize.width, 4000)
        XCTAssertNotNil(filter.outputImage)
        XCTAssertNotNil(CGImageSourceCreateWithURL(result.jpeg as CFURL, nil))
    }
}
