import CoreImage
@testable import LightsmithKit
import XCTest

final class LibRawBackingTests: XCTestCase {
    func testOnlyXTransRAFsDecodeWithLibRaw() throws {
        XCTAssertFalse(LibRawBacking.uses(URL(fileURLWithPath: "/x/DSC_0001.NEF")))
        XCTAssertFalse(LibRawBacking.uses(URL(fileURLWithPath: "/x/DSCF0001.RAF")), "missing")
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let notARAF = dir.appendingPathComponent("DSCF0001.RAF")
        try Data(count: 4096).write(to: notARAF)
        XCTAssertFalse(LibRawBacking.uses(notARAF), "LibRaw can't open it")
        XCTAssertFalse(LibRawBacking.needsPreparing(notARAF))
        guard let raf = FilmPathProbeTests.rafs.first(where: { $0.pathExtension.uppercased() == "RAF" }) else { return }
        XCTAssertTrue(LibRawBacking.uses(raf), raf.lastPathComponent)
    }

    /// A RAF whose backing failed decodes with Core Image after, and isn't tried again.
    func testAFailedBackingIsNotTriedAgain() throws {
        guard let raf = FilmPathProbeTests.rafs.first(where: { $0.pathExtension.uppercased() == "RAF" }) else {
            throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.")
        }
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent(raf.lastPathComponent)
        try FileManager.default.copyItem(at: raf, to: copy)
        XCTAssertTrue(LibRawBacking.uses(copy))
        LibRawBacking.failed(copy)
        XCTAssertFalse(LibRawBacking.uses(copy))
        XCTAssertFalse(LibRawBacking.needsPreparing(copy))
    }

    /// An export makes the RAF's cached backing, the first to be trimmed, and decodes from it;
    /// a second export (or the editor) finds it.
    func testAnExportsBackingIsCachedAsLeastRecentlyUsed() throws {
        guard let raf = FilmPathProbeTests.rafs.first(where: { $0.pathExtension.uppercased() == "RAF" }) else {
            throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.")
        }
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent(raf.lastPathComponent)
        try FileManager.default.copyItem(at: raf, to: copy)
        let cached = try XCTUnwrap(LibRawBacking.cacheURL(for: copy))
        try? FileManager.default.removeItem(at: cached)
        defer { try? FileManager.default.removeItem(at: cached) }
        XCTAssertTrue(LibRawBacking.needsPreparing(copy))
        let used = try LibRawBacking.exporting(copy) { LibRawBacking.backing(for: copy) }
        XCTAssertEqual(used, cached)
        let modified = try XCTUnwrap(cached.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        XCTAssertLessThan(modified.timeIntervalSince1970, 3600, "the oldest, despite the export's reads")
        XCTAssertFalse(LibRawBacking.needsPreparing(copy))
    }

    /// Edits that move Radius, Threshold or Halo save as 29, so older apps leave them alone.
    func testSharpenerControlsSaveAsVersion29() {
        var s = EditSettings()
        s.noise = EditSettings.Noise(luminance: 0.2, color: 0.5, sharpness: 0.8)
        XCTAssertLessThan(s.forStorage.version, EditSettings.sharpenerVersion)
        s.noise?.radius = 1.5
        XCTAssertEqual(s.forStorage.version, EditSettings.sharpenerVersion)
        s.noise?.radius = EditSettings.Noise.defaultRadius
        s.noise?.halo = 0.4
        XCTAssertEqual(s.forStorage.version, EditSettings.sharpenerVersion)
    }

    private func temporaryFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Dec 14's builds could save an edit on Apple as version 27: it opens as any other edit.
    func testAVersion27EditNamingADecoderOpens() throws {
        let s = try XCTUnwrap(EditSettings.decode(Data(#"{"version":27,"exposure":0.5,"rawDecoder":"apple"}"#.utf8)))
        XCTAssertEqual(s.exposure, 0.5)
        XCTAssertFalse(s.isFromNewerApp)
        XCTAssertFalse(String(decoding: try s.encoded(), as: UTF8.self).contains("rawDecoder"))
    }

    func testNoiseFromBeforeTheSharpenerControlsGetsTheirDefaults() throws {
        let old = #"{"luminance":0.2,"color":0.6,"sharpness":0.85}"#
        let n = try JSONDecoder().decode(EditSettings.Noise.self, from: Data(old.utf8))
        XCTAssertEqual(n, EditSettings.Noise(luminance: 0.2, color: 0.6, sharpness: 0.85))
        XCTAssertEqual(n.radius, 0.8); XCTAssertEqual(n.threshold, 1); XCTAssertEqual(n.halo, 0)
        var changed = n
        changed.radius = 1.4; changed.halo = 0.5
        XCTAssertEqual(try JSONDecoder().decode(EditSettings.Noise.self, from: JSONEncoder().encode(changed)), changed)
    }

    func testCacheNameIgnoresTheModificationDate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let raf = dir.appendingPathComponent("DSCF0001.RAF")
        try Data(count: 1234).write(to: raf)
        let first = LibRawBacking.cacheURL(for: raf)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: raf.path)
        XCTAssertEqual(LibRawBacking.cacheURL(for: raf), first)
        XCTAssertTrue(first?.lastPathComponent.hasPrefix("DSCF0001-1234-") == true)
    }

    /// Two photos with the same name and size (uncompressed RAFs from two bodies) get their own.
    func testCacheNameTellsSameNamedSameSizedPhotosApart() throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a", isDirectory: true), b = dir.appendingPathComponent("b", isDirectory: true)
        for (folder, byte) in [(a, UInt8(1)), (b, UInt8(2))] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var data = Data(count: 1234)
            data[100] = byte
            try data.write(to: folder.appendingPathComponent("DSCF0001.RAF"))
        }
        let first = try XCTUnwrap(LibRawBacking.cacheURL(for: a.appendingPathComponent("DSCF0001.RAF")))
        let second = try XCTUnwrap(LibRawBacking.cacheURL(for: b.appendingPathComponent("DSCF0001.RAF")))
        XCTAssertNotEqual(first, second)
    }

    /// Interrupted writes' ".partial"s go once they're stale, and backings in older formats.
    func testStalePartialsAndOldFormatsAreDeleted() throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = ["P-1-ab\(LibRawBacking.formatSuffix)", "P-1-v4.dng", "Q\(LibRawBacking.formatSuffix).x.partial",
                     "R\(LibRawBacking.formatSuffix).y.partial"]
        for name in names { try Data(count: 10).write(to: dir.appendingPathComponent(name)) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)],
                                              ofItemAtPath: dir.appendingPathComponent(names[2]).path)
        LibRawBacking.removeOldFormats(in: dir)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)), [names[0], names[3]])
    }

    func testTrimDropsTheLeastRecentlyUsedPastTheLimit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        var files: [URL] = []
        for i in 0..<4 {
            let f = dir.appendingPathComponent("P\(i).dng")
            try Data(count: 100).write(to: f)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(i) * 60)], ofItemAtPath: f.path)
            files.append(f)
        }
        // The oldest is the one being kept: the next oldest go instead.
        LibRawBacking.trim(in: dir, keeping: files[0], limit: 250)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(left, ["P0.dng", "P3.dng"])
    }

    func testDetailControlsChangeTheBackedPicture() throws {
        // A noisy grey ramp with an edge: each control changes it, and nothing at 0.
        let w = 64, h = 64
        var px = [Float](repeating: 1, count: w * h * 4)
        var seed: UInt64 = 1
        for y in 0..<h { for x in 0..<w {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let n = Float(Int(seed >> 33) % 1000) / 1000 * 0.04 - 0.02
            let v: Float = (x < w / 2 ? 0.1 : 0.4) + n
            for c in 0..<3 { px[(y * w + x) * 4 + c] = v }
        } }
        let image = CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: w * 16,
                            size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        let ctx = CIContext()
        func render(_ n: EditSettings.Noise) -> [Float] {
            var out = [Float](repeating: 0, count: w * h * 4)
            ctx.render(LibRawBacking.detail(image, noise: n, scale: 1), toBitmap: &out, rowBytes: w * 16,
                       bounds: image.extent, format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
            return out
        }
        func diff(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).map { abs($0 - $1) }.max() ?? 0 }
        let off = EditSettings.Noise(luminance: 0, color: 0, sharpness: 0)
        XCTAssertLessThan(diff(render(off), px), 1e-3)
        XCTAssertGreaterThan(diff(render(EditSettings.Noise(luminance: 1, color: 0, sharpness: 0)), px), 1e-3)
        let sharp = EditSettings.Noise(luminance: 0, color: 0, sharpness: 0.85)
        XCTAssertGreaterThan(diff(render(sharp), px), 1e-3)
        var wide = sharp; wide.radius = 2
        XCTAssertGreaterThan(diff(render(wide), render(sharp)), 1e-3)
        var held = sharp; held.halo = 1
        XCTAssertGreaterThan(diff(render(held), render(sharp)), 1e-4)
        var threshold = sharp; threshold.threshold = 20
        XCTAssertGreaterThan(diff(render(threshold), render(sharp)), 1e-4)
    }
}

extension LibRawBacking {
    /// Runs `body` with every RAW on Core Image's decode (`forcesApple`), for probes comparing.
    static func onApple<T>(_ body: () throws -> T) rethrows -> T {
        forcesApple = true
        defer { forcesApple = false }
        return try body()
    }
}
