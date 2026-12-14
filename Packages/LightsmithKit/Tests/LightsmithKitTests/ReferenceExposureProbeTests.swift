import CoreImage
@testable import LightsmithKit
import XCTest

/// Where the photos sit at their base exposure (`docs/MASKS-PLAN.md`, the reference decode, R1):
/// the whole frame's log-average luminance (geometric mean of linear Rec.709 Y), in stops from
/// 0.18, on a 256 px decode at the reading's settings (Neutral, as shot, tuned noise reduction).
/// RAFs (and DNGs) from LIGHTSMITH_RAF_DIR and its subfolders (`AutoReference.rafsUnderFolder`).
final class ReferenceExposureProbeTests: XCTestCase {
    /// The photo's whole-frame log-average and median luminance at the reference decode, stops
    /// from 0.18, and the share of pixels clipped (any channel at 0.99 or over).
    static func levels(_ source: EditRenderer.Source) throws -> (logAverage: Double, median: Double, clipped: Double) {
        let image = try EditRenderer.decode(source, settings: ReferenceDecode.settings(for: source), scale: source.scale(forLongEdge: 256))
        let px = EditRenderer.rgbaFloats(image, bounds: image.extent.integral, colorSpace: EditRenderer.linearSRGB)
        var logs: [Double] = []
        var clipped = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            logs.append(log2(max(FilmPathProbeTests.luma(SIMD3(px[i], px[i + 1], px[i + 2])), 1.0 / 4096)) - log2(0.18))
            if max(px[i], px[i + 1], px[i + 2]) >= 0.99 { clipped += 1 }
        }
        return (logs.reduce(0, +) / Double(logs.count), FilmPathProbeTests.median(logs), Double(clipped) / Double(logs.count))
    }

    func testLogAverageAtBaseExposure() throws {
        var rows: [(String, Double, Double, Double, Double)] = []
        for url in try AutoReference.rafsUnderFolder() {
            guard let source = try? EditRenderer.Source(url: url) else { continue }
            let l = try Self.levels(source)
            rows.append((url.lastPathComponent, l.logAverage, l.median, l.clipped, source.exposureCompensation))
        }
        var report = "LOG-AVERAGE AT BASE EXPOSURE (stops from 0.18), \(rows.count) photos\n"
        for r in rows.sorted(by: { $0.1 < $1.1 }) {
            report += String(format: "  %@  log-avg %+.2f  comp %+.2f  undone %+.2f  clipped %.1f%%\n", r.0, r.1, r.4, r.1 - r.4, 100 * r.3)
        }
        let undone = rows.map { $0.1 - $0.4 }.sorted()
        report += String(format: "compensation undone: median %+.2f; quartiles %+.2f / %+.2f; range %+.2f to %+.2f\n",
                         undone[undone.count / 2], undone[undone.count / 4], undone[3 * undone.count / 4], undone.first!, undone.last!)
        let means = rows.map(\.1).sorted()
        report += String(format: "median of log-averages %+.2f; quartiles %+.2f / %+.2f; range %+.2f to %+.2f\n",
                         means[means.count / 2], means[means.count / 4], means[3 * means.count / 4], means.first!, means.last!)
        print(report)
    }
}
