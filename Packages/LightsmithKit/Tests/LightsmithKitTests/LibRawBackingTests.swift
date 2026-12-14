import CoreImage
@testable import LightsmithKit
import XCTest

final class LibRawBackingTests: XCTestCase {
    func testRAFsDecodeWithLibRawOtherRAWsWithApple() {
        XCTAssertTrue(LibRawBacking.uses(URL(fileURLWithPath: "/x/DSCF0001.RAF")))
        XCTAssertTrue(LibRawBacking.uses(URL(fileURLWithPath: "/x/DSCF0001.raf")))
        XCTAssertFalse(LibRawBacking.uses(URL(fileURLWithPath: "/x/DSC_0001.NEF")))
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

final class LibRawBackingCacheTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LibRawBackingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// A RAF found not to be X-Trans (its marker) decodes with Core Image, as any other RAW.
    func testARAFMarkedNotXTransDecodesWithApple() throws {
        let raw = try temporaryFolder().appendingPathComponent("DSCF\(UInt32.random(in: 0...UInt32.max)).RAF")
        try Data(count: 1234).write(to: raw)
        let marker = try XCTUnwrap(LibRawBacking.markerURL(for: raw))
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: marker.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: marker) }
        XCTAssertTrue(LibRawBacking.cannotBack(raw))
        XCTAssertFalse(LibRawBacking.uses(raw))
        XCTAssertFalse(LibRawBacking.needsPreparing(raw))
    }

    /// An export's own backing is seen by its own decodes, not by anyone else's.
    func testAnExportsBackingIsItsOwn() throws {
        let folder = try temporaryFolder()
        let raw = folder.appendingPathComponent("DSCF\(UInt32.random(in: 0...UInt32.max)).RAF")
        try Data(count: 99).write(to: raw)
        let dng = folder.appendingPathComponent("backing.dng")
        try Data(count: 1).write(to: dng)
        XCTAssertNil(LibRawBacking.backing(for: raw))
        let seen = LibRawBacking.$exportBacking.withValue(.init(raw: raw.standardizedFileURL.path, dng: dng)) {
            LibRawBacking.backing(for: raw)
        }
        XCTAssertEqual(seen, dng)
        XCTAssertNil(LibRawBacking.backing(for: raw), "gone after the export")
    }

    /// A conversion cut short is deleted once it's old; one under way is left alone.
    func testOldPartialConversionsAreDeleted() throws {
        let folder = try temporaryFolder()
        let old = folder.appendingPathComponent("A-1\(LibRawBacking.formatSuffix).partial")
        let fresh = folder.appendingPathComponent("B-2\(LibRawBacking.formatSuffix).partial")
        let marker = folder.appendingPathComponent("C-3\(LibRawBacking.formatSuffix).none")
        for url in [old, fresh, marker] { try Data(count: 1).write(to: url) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: old.path)
        LibRawBacking.removeOldFormats(in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "markers of this format stay")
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
