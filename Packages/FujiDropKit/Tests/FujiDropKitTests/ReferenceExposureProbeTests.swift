import CoreImage
@testable import FujiDropKit
import XCTest

/// Where the photos sit at their base exposure (`docs/MASKS-PLAN.md`, the reference decode, R1):
/// the whole frame's log-average luminance (geometric mean of linear Rec.709 Y), in stops from
/// 0.18, on a 256 px decode at the reading's settings (Neutral, as shot, tuned noise reduction).
/// RAFs (and DNGs) from FUJIDROP_RAF_DIR and its subfolders.
final class ReferenceExposureProbeTests: XCTestCase {
    func testLogAverageAtBaseExposure() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUJIDROP_RAF_DIR"] else { throw XCTSkip("Set FUJIDROP_RAF_DIR.") }
        let files = FileManager.default.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { ["RAF", "DNG"].contains($0.pathExtension.uppercased()) }
            .filter { !$0.path.contains("excluded") && !$0.path.contains("backup") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var rows: [(String, Double, Double, Double, Double)] = []
        for url in files {
            guard let source = try? EditRenderer.Source(url: url) else { continue }
            let reading = PhotoReading(source, baseExposure: source.filmBaseExposure)
            let image = try EditRenderer.decode(source, settings: reading.settings, scale: source.scale(forLongEdge: 256))
            let e = image.extent.integral
            var px = [Float](repeating: 0, count: Int(e.width) * Int(e.height) * 4)
            EditRenderer.context.render(image, toBitmap: &px, rowBytes: Int(e.width) * 16, bounds: e, format: .RGBAf,
                                        colorSpace: EditRenderer.linearSRGB)
            var logs: [Double] = []
            var clipped = 0
            for i in stride(from: 0, to: px.count, by: 4) {
                let y = 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
                logs.append(log2(max(y, 1.0 / 4096)))
                if max(px[i], px[i + 1], px[i + 2]) >= 0.99 { clipped += 1 }
            }
            let mean = logs.reduce(0, +) / Double(logs.count) - log2(0.18)
            let median = logs.sorted()[logs.count / 2] - log2(0.18)
            rows.append((url.lastPathComponent, mean, median, Double(clipped) / Double(logs.count), source.exposureCompensation))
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
