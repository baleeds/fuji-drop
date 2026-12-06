import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A photo's auto masks and what was measured with them, saved with the keeper
/// (docs/MASKS-PLAN.md M2), so the editor, export and every device render the same masks
/// without measuring. Measured once from the reference decode
/// (`ReferenceDecode`); a new model, system or reference decode never replaces them: only
/// Regenerate does (`generation` + 1).
///
/// Saved as files named by their content, written once: this record (JSON, `stored()`; a
/// photo with faces is a few hundred KB, mostly the face points) and each mask (`MaskFile`,
/// PNG). The keeper's item holds only a `Ref` to the record, so the item stays small.
public struct PhotoMeasurements: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version = PhotoMeasurements.currentVersion
    /// 1 when first measured; + 1 per Regenerate.
    public var generation: Int
    /// When measured, and on which device (`DeviceID`), to settle two devices measuring at once.
    public var made: Date
    public var device: String
    /// What was measured, its masks' planes left out (`masks` names their files). Its key says
    /// with which system, models and reference decode: provenance, never a reason to measure again.
    public var measured: EditMasks.Snapshot
    /// Each mask's file, by kind (as `EditMasks.Snapshot.planes`).
    public var masks: [String: MaskFile]

    /// What the keeper's item holds (`KeeperItem.measurements`): the record's file and what
    /// settles two devices' measurements without reading it.
    public struct Ref: Codable, Sendable, Hashable {
        public var generation: Int
        public var made: Date
        public var device: String
        /// The record's file, "<hash>.json".
        public var file: String

        /// Of two devices' measurements, the one every device keeps: the latest generation, then
        /// the first measured (then the device, so it's never a tie).
        public static func preferred(_ a: Ref, _ b: Ref) -> Ref {
            if a.generation != b.generation { return a.generation > b.generation ? a : b }
            if a.made != b.made { return a.made < b.made ? a : b }
            if a.device != b.device { return a.device < b.device ? a : b }
            return a.file <= b.file ? a : b
        }
    }

    /// The record as its file (JSON) and the reference to it, named by its hash.
    public func stored() -> (ref: Ref, data: Data)? {
        guard let data = try? LibraryCoding.encoder().encode(self) else { return nil }
        let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ".json"
        return (Ref(generation: generation, made: made, device: device, file: name), data)
    }

    /// Written by a newer app: kept as it is, not read.
    public var isReadable: Bool { version <= Self.currentVersion }

    /// `masks` measured from `source`'s reference decode, as a record and its mask files (PNG,
    /// by file name, "<hash>.png"). Nil if a mask can't be read.
    public static func make(_ masks: EditMasks, of source: EditRenderer.Source, generation: Int = 1,
                            device: String, made: Date = Date()) -> (PhotoMeasurements, [String: Data])? {
        guard var snapshot = masks.snapshot(of: source) else { return nil }
        var files: [String: MaskFile] = [:], data: [String: Data] = [:]
        for (kind, plane) in snapshot.planes {
            guard let (file, png) = MaskFile.make(plane) else { return nil }
            files[kind] = file
            if let png { data[file.fileName] = png }
        }
        snapshot.planes = [:]
        // Rounded as the library's dates are, so the record reads back equal.
        return (PhotoMeasurements(generation: generation, made: LibraryCoding.rounded(made), device: device, measured: snapshot,
                                  masks: files), data)
    }

    /// The files the masks need, by name (none for an empty mask).
    public var files: Set<String> { Set(masks.values.compactMap { $0.isEmpty ? nil : $0.fileName }) }

    /// The masks back, from their files (`file(name)`, PNG). Nil if one is missing or unreadable.
    public func masks(files file: (String) -> Data?) -> EditMasks? {
        guard isReadable else { return nil }
        var snapshot = measured
        for (kind, ref) in masks {
            guard let plane = ref.plane(ref.isEmpty ? nil : file(ref.fileName)) else { return nil }
            snapshot.planes[kind] = plane
        }
        return EditMasks(restoring: snapshot)
    }
}

/// One 8-bit mask as saved: cropped to what's over 0 plus a margin, as a grayscale PNG named by
/// the hash of its pixels, placed back in its frame on reading.
public struct MaskFile: Codable, Sendable, Hashable {
    /// Hex SHA-256 of the frame, the box and the cropped pixels: the file's name. Two devices
    /// measuring the same pixels name the file alike.
    public var hash: String
    /// The whole mask: its origin (image coordinates) and size.
    public var x: Double
    public var y: Double
    public var width: Int
    public var height: Int
    /// The crop, in pixels from the top left; empty when the mask is all 0 (no file).
    public var left: Int
    public var top: Int
    public var boxWidth: Int
    public var boxHeight: Int

    public var isEmpty: Bool { boxWidth == 0 || boxHeight == 0 }
    /// Its file's name: "<hash>.png".
    public var fileName: String { "\(hash).png" }

    static let margin = 8

    /// The file for `plane` (8-bit) and its PNG (nil for an empty mask).
    static func make(_ plane: MaskPlane) -> (MaskFile, Data?)? {
        guard plane.depth == .uint8, plane.data.count == plane.width * plane.height else { return nil }
        let (w, h) = (plane.width, plane.height)
        var (x0, y0, x1, y1) = (w, h, -1, -1)
        plane.data.withUnsafeBytes { (px: UnsafeRawBufferPointer) in
            for y in 0..<h {
                var first = -1, last = -1
                for x in 0..<w where px[y * w + x] > 0 {
                    if first < 0 { first = x }
                    last = x
                }
                guard first >= 0 else { continue }
                (x0, x1) = (min(x0, first), max(x1, last))
                (y0, y1) = (min(y0, y), y)
            }
        }
        var file = MaskFile(hash: "", x: plane.x, y: plane.y, width: w, height: h, left: 0, top: 0, boxWidth: 0, boxHeight: 0)
        guard x1 >= 0 else {
            file.hash = digest(file, Data())
            return (file, nil)
        }
        (x0, y0) = (max(0, x0 - margin), max(0, y0 - margin))
        (x1, y1) = (min(w - 1, x1 + margin), min(h - 1, y1 + margin))
        (file.left, file.top, file.boxWidth, file.boxHeight) = (x0, y0, x1 - x0 + 1, y1 - y0 + 1)
        var crop = Data(count: file.boxWidth * file.boxHeight)
        crop.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            plane.data.withUnsafeBytes { (px: UnsafeRawBufferPointer) in
                for row in 0..<file.boxHeight {
                    let from = (y0 + row) * w + x0
                    out.baseAddress!.advanced(by: row * file.boxWidth).copyMemory(from: px.baseAddress!.advanced(by: from),
                                                                                 byteCount: file.boxWidth)
                }
            }
        }
        guard let png = encodePNG(crop, width: file.boxWidth, height: file.boxHeight) else { return nil }
        file.hash = digest(file, crop)
        return (file, png)
    }

    /// The whole mask from its PNG (nil data for an empty one). Nil if the PNG doesn't read back
    /// at the box's size.
    func plane(_ png: Data?) -> MaskPlane? {
        var full = Data(count: width * height)
        if !isEmpty {
            guard let png, let crop = Self.decodePNG(png, width: boxWidth, height: boxHeight),
                  left + boxWidth <= width, top + boxHeight <= height else { return nil }
            full.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
                crop.withUnsafeBytes { (px: UnsafeRawBufferPointer) in
                    for row in 0..<boxHeight {
                        out.baseAddress!.advanced(by: (top + row) * width + left)
                            .copyMemory(from: px.baseAddress!.advanced(by: row * boxWidth), byteCount: boxWidth)
                    }
                }
            }
        }
        return MaskPlane(x: x, y: y, width: width, height: height, depth: .uint8, data: full)
    }

    private static func digest(_ file: MaskFile, _ crop: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("\(file.width)x\(file.height) \(file.left),\(file.top) \(file.boxWidth)x\(file.boxHeight)\n".utf8))
        hasher.update(data: crop)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func encodePNG(_ bytes: Data, width: Int, height: Int) -> Data? {
        guard let provider = CGDataProvider(data: bytes as CFData),
              let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// The PNG's gray levels, rows top first, exactly as stored.
    static func decodePNG(_ png: Data, width: Int, height: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(png as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil), cg.width == width, cg.height == height else { return nil }
        if cg.bitsPerComponent == 8, cg.bitsPerPixel == 8, let data = cg.dataProvider?.data as Data? {
            guard cg.bytesPerRow != width else { return data.prefix(width * height) }
            var rows = Data(capacity: width * height)
            for row in 0..<height { rows.append(data[row * cg.bytesPerRow..<row * cg.bytesPerRow + width]) }
            return rows
        }
        var px = Data(count: width * height)
        let drawn = px.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) -> Bool in
            guard let ctx = CGContext(data: out.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? px : nil
    }
}
