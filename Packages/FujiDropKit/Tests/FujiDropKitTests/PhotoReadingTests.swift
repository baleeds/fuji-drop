@testable import FujiDropKit
import CoreImage
import Foundation
import XCTest

/// The shared photo reading (`PhotoReading`): each piece measured once, and what it gives the
/// tools is what they measured on their own.
final class PhotoReadingTests: XCTestCase {
    func testOnceWorksItOutOnceWhoeverAsks() {
        let once = Once<Int>()
        let calls = LockedCount()
        var got = [Int](repeating: 0, count: 16)
        got.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: 16) { i in
                out[i] = once.get { () -> Int in
                    calls.add()
                    Thread.sleep(forTimeInterval: 0.05)
                    return 42
                }
            }
        }
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(Set(got), [42])
    }

    func testAThrownErrorIsKept() {
        struct Failed: Error {}
        let once = Once<Int>()
        XCTAssertThrowsError(try once.get { () throws -> Int in throw Failed() })
        XCTAssertThrowsError(try once.get { () throws -> Int in 1 })
    }

    /// On the samples: the reading's masks and Auto match `EditMasks.measure` and `AutoAdjust`
    /// run separately, its decode is the editor's preview decode for a new edit, and once primed,
    /// Auto is only the solve. Needs FUJIDROP_SAMPLES=1; run with `tools/auto-tests.sh PhotoReadingTests`.
    func testTheReadingMatchesTheToolsOnTheSamples() throws {
        let urls = Array(AutoReference.rafs.prefix(6))
        guard !urls.isEmpty else { throw XCTSkip("Set FUJIDROP_SAMPLES=1 (samples/*.RAF).") }
        for url in urls {
            let name = url.lastPathComponent
            let source = try EditRenderer.Source(url: url)
            let opened = EditSettings.unedited(source)
            let reading = PhotoReading(source, baseExposure: opened.baseExposure)
            XCTAssertTrue(reading.settings.sameDecode(as: opened), name)

            // The decode: what the preview would decode for a new edit.
            let preview = try EditRenderer.decode(source, settings: opened,
                                                  scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
            let decoded = try reading.decoded
            XCTAssertEqual(decoded.extent.integral, preview.extent.integral, name)
            let patch = CGRect(x: decoded.extent.midX - 8, y: decoded.extent.midY - 8, width: 16, height: 16).integral
            let a = EditRenderer.rgbaFloats(decoded, bounds: patch, colorSpace: EditRenderer.linearSRGB)
            let b = EditRenderer.rgbaFloats(preview, bounds: patch, colorSpace: EditRenderer.linearSRGB)
            let worst = zip(a, b).map { abs($0 - $1) / max(abs($1), 1e-3) }.max() ?? 0
            XCTAssertLessThan(worst, 0.01, "\(name): decode differs from the preview's")

            // Primed, then Auto: only the solve is left.
            let t0 = Date()
            reading.prime([.analysis, .faces, .people, .subject, .scene])
            reading.prime([.masks, .autoScene])
            let primed = Date().timeIntervalSince(t0)
            let t1 = Date()
            let scene = try reading.autoScene
            let solved = scene.solve(targets: AutoTuning.targets.adjusted(for: scene.classes), settings: opened)
            let tap = Date().timeIntervalSince(t1)
            print(String(format: "%@: primed in %.2f s, Auto's tap %.3f s (%@)", name, primed, tap, reading.timings))

            // The same as each tool on its own.
            let alone = try AutoAdjust.solve(source, settings: opened)
            XCTAssertEqual(solved.values, alone.values, name)
            let masks = try reading.masks
            let measured = try EditMasks.measure(source, baseExposure: opened.baseExposure)
            for region in MaskRegion.allCases {
                XCTAssertEqual(masks.coverage(region) ?? 0, measured.coverage(region) ?? 0, accuracy: 0.002,
                               "\(name) \(region)")
            }
            XCTAssertEqual(masks.faces?.faces.count, measured.faces?.faces.count, name)
        }
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
