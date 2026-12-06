import CoreImage
@testable import FujiDropKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// What masks take on disk (`docs/MASKS-PLAN.md`, M1, "Storage and sync"): every sample's masks
/// from its reference decode, each 8-bit, cropped to its bounding box (any pixel over 0) plus an
/// 8 px margin, compressed as PNG (lossless) and as HEIF (quality 1, from an RGB copy: HEIC won't
/// take one channel; with its largest error).
/// Scene maps at their grid. RAFs (and DNGs) from FUJIDROP_RAF_DIR and its subfolders.
final class MaskSizeProbeTests: XCTestCase {
    struct Size { var raw = 0, png = 0, heif = 0, heifError = 0 }

    func testMaskSizes() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUJIDROP_RAF_DIR"] else { throw XCTSkip("Set FUJIDROP_RAF_DIR.") }
        let files = FileManager.default.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { ["RAF", "DNG"].contains($0.pathExtension.uppercased()) }
            .filter { !$0.path.contains("excluded") && !$0.path.contains("backup") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var byKind: [String: [Size]] = [:]
        var report = "MASK SIZES (KB): per photo, masks, raw full-frame, cropped raw, PNG, HEIF (largest HEIF error, levels)\n"
        var photoPNG: [Int] = [], photoHEIF: [Int] = []
        for url in files {
            let source = try EditRenderer.Source(url: url)
            let masks = try PhotoReading(reference: source).masks
            var planes: [(String, CIImage)] = []
            if let p = masks.people { planes += [("person", p.person), ("skin", p.skin)] }
            if let s = masks.subject { planes.append(("subject", s.subject)) }
            for (part, image) in masks.faces?.masks ?? [:] { planes.append(("face \(part)", image)) }
            for (group, image) in masks.scene?.maps ?? [:] { planes.append(("scene \(group) (grid)", image)) }
            var total = Size(), fullRaw = 0
            for (kind, image) in planes {
                guard let plane = MaskPlane(image, depth: .uint8) else { continue }
                fullRaw += plane.data.count
                guard let size = try Self.sizes(plane) else { continue }
                byKind[kind.hasPrefix("scene") ? "scene (grid)" : kind.hasPrefix("face") ? "face parts (each)" : kind, default: []]
                    .append(size)
                total.raw += size.raw
                total.png += size.png
                total.heif += size.heif
                total.heifError = max(total.heifError, size.heifError)
            }
            photoPNG.append(total.png)
            photoHEIF.append(total.heif)
            report += String(format: "  %@  %2d masks  %6d  %6d  %5d  %5d (%d)\n", url.lastPathComponent, planes.count, fullRaw / 1024,
                             total.raw / 1024, total.png / 1024, total.heif / 1024, total.heifError)
        }
        func median(_ v: [Int]) -> Int { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
        report += String(format: "per photo, median: PNG %d KB, HEIF %d KB; largest PNG %d KB\n", median(photoPNG) / 1024,
                         median(photoHEIF) / 1024, (photoPNG.max() ?? 0) / 1024)
        report += "per mask, median (largest) KB: cropped raw, PNG, HEIF\n"
        for (kind, sizes) in byKind.sorted(by: { $0.key < $1.key }) {
            report += String(format: "  %-20@ n=%3d  %5d  %4d (%4d)  %4d (%4d)\n", kind, sizes.count, median(sizes.map(\.raw)) / 1024,
                             median(sizes.map(\.png)) / 1024, (sizes.map(\.png).max() ?? 0) / 1024,
                             median(sizes.map(\.heif)) / 1024, (sizes.map(\.heif).max() ?? 0) / 1024)
        }
        print(report)
    }

    /// `plane` cropped to what's over 0 plus 8 px, raw and compressed; nil if it's all 0.
    static func sizes(_ plane: MaskPlane) throws -> Size? {
        let (w, h) = (plane.width, plane.height)
        let bytes = [UInt8](plane.data)
        var (x0, y0, x1, y1) = (w, h, -1, -1)
        for y in 0..<h {
            for x in 0..<w where bytes[y * w + x] > 0 {
                (x0, y0, x1, y1) = (min(x0, x), min(y0, y), max(x1, x), max(y1, y))
            }
        }
        guard x1 >= 0 else { return nil }
        let margin = 8
        (x0, y0, x1, y1) = (max(0, x0 - margin), max(0, y0 - margin), min(w - 1, x1 + margin), min(h - 1, y1 + margin))
        let cw = x1 - x0 + 1, ch = y1 - y0 + 1
        var crop = [UInt8](repeating: 0, count: cw * ch)
        for y in 0..<ch { for x in 0..<cw { crop[y * cw + x] = bytes[(y0 + y) * w + x0 + x] } }
        let gray = CGColorSpaceCreateDeviceGray()
        let cg = try XCTUnwrap(CGImage(width: cw, height: ch, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: cw, space: gray,
                                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                       provider: CGDataProvider(data: Data(crop) as CFData)!, decode: nil, shouldInterpolate: false,
                                       intent: .defaultIntent))
        var size = Size(raw: crop.count)
        size.png = try encode(cg, .png, quality: nil).count
        // HEIC won't take one channel: the same grey as RGB (it stores luma and chroma apart).
        let rgbContext = try XCTUnwrap(CGContext(data: nil, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4,
                                                 space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        rgbContext.draw(cg, in: CGRect(x: 0, y: 0, width: cw, height: ch))
        let heif = try encode(try XCTUnwrap(rgbContext.makeImage()), .heic, quality: 1)
        size.heif = heif.count
        // The HEIF read back, against the crop.
        if let src = CGImageSourceCreateWithData(heif as CFData, nil), let back = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            var px = [UInt8](repeating: 0, count: cw * ch)
            let ctx = CGContext(data: &px, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw, space: gray,
                                bitmapInfo: CGImageAlphaInfo.none.rawValue)
            ctx?.draw(back, in: CGRect(x: 0, y: 0, width: cw, height: ch))
            size.heifError = zip(px, crop).map { abs(Int($0) - Int($1)) }.max() ?? 0
        }
        return size
    }

    static func encode(_ image: CGImage, _ type: UTType, quality: Double?) throws -> Data {
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary })
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
}
