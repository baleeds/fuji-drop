import CoreImage
@testable import FujiDropKit
import XCTest

/// Do 8-bit masks render as float ones did? (`docs/MASKS-PLAN.md`, M1.) Renders each photo's Auto
/// edit (with its regions and Face Enhance) at 1500 px into FUJIDROP_OUT/<name>.rgba, and the
/// edit into <name>.json, which a later run (on another branch) reads instead of solving again,
/// so both render the same settings. Compare two runs' folders with `testCompare`
/// (FUJIDROP_OUT and FUJIDROP_OTHER). RAFs from FUJIDROP_TEST_RAF (comma-separated paths).
final class MaskDepthProbeTests: XCTestCase {
    func testRender() throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["FUJIDROP_OUT"], let rafs = env["FUJIDROP_TEST_RAF"] else { throw XCTSkip("Set FUJIDROP_OUT, FUJIDROP_TEST_RAF.") }
        let dir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for path in rafs.split(separator: ",").map(String.init) {
            let source = try EditRenderer.Source(url: URL(fileURLWithPath: path))
            let name = source.url.deletingPathExtension().lastPathComponent
            let opened = EditSettings.unedited(source)
            let reading = PhotoReading(source, baseExposure: opened.baseExposure)
            let masks = try reading.masks
            let json = dir.appendingPathComponent("\(name).json")
            let s: EditSettings
            if let data = try? Data(contentsOf: json) {
                s = try JSONDecoder().decode(EditSettings.self, from: data)
            } else {
                s = try AutoAdjust.solve(source, settings: opened, faces: masks.faces).withRegions(masks).settings
                try JSONEncoder().encode(s).write(to: json)
            }
            let decoded = try reading.decoded
            let finished = EditRenderer.finish(decoded, settings: s, analysis: try reading.analysis, masks: masks,
                                               noiseISO: source.noiseISO)
            let e = decoded.extent.integral
            var px = [UInt8](repeating: 0, count: Int(e.width) * Int(e.height) * 4)
            EditRenderer.context.render(finished, toBitmap: &px, rowBytes: Int(e.width) * 4, bounds: e, format: .RGBA8,
                                        colorSpace: SRGB.space)
            try Data(px).write(to: dir.appendingPathComponent("\(name).rgba"))
            print("MASK DEPTH rendered \(name) \(Int(e.width))×\(Int(e.height)), masks in use \(s.masksInUse.map { "\($0)" }.sorted())")
        }
    }

    func testCompare() throws {
        let env = ProcessInfo.processInfo.environment
        guard let a = env["FUJIDROP_OUT"], let b = env["FUJIDROP_OTHER"] else { throw XCTSkip("Set FUJIDROP_OUT, FUJIDROP_OTHER.") }
        let names = try FileManager.default.contentsOfDirectory(atPath: a).filter { $0.hasSuffix(".rgba") }.sorted()
        var report = "MASK DEPTH: 8-bit (\(a)) vs float (\(b)), per photo: values differing, by > 1 and > 2 levels, most, mean\n"
        for name in names {
            let x = [UInt8](try Data(contentsOf: URL(fileURLWithPath: a).appendingPathComponent(name)))
            let y = [UInt8](try Data(contentsOf: URL(fileURLWithPath: b).appendingPathComponent(name)))
            XCTAssertEqual(x.count, y.count, name)
            var differ = 0, over1 = 0, over2 = 0, most = 0, sum = 0, n = 0
            for i in 0..<min(x.count, y.count) where i % 4 != 3 {
                let d = abs(Int(x[i]) - Int(y[i]))
                n += 1
                sum += d
                if d > 0 { differ += 1 }
                if d > 1 { over1 += 1 }
                if d > 2 { over2 += 1 }
                most = max(most, d)
            }
            report += String(format: "  %@  %.2f%%  %.3f%%  %.4f%%  %d  %.4f\n", name, 100 * Double(differ) / Double(n),
                             100 * Double(over1) / Double(n), 100 * Double(over2) / Double(n), most, Double(sum) / Double(n))
        }
        print(report)
    }
}
