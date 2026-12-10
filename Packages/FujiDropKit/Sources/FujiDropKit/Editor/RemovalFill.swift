import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import CryptoKit
import Foundation

/// Fills a removal's area (docs/REMOVE-PLAN.md): LaMa 512 (Big-LaMa, `tools/lama`) on the decoded
/// light, as step 1 measured it.
///
/// 1. The decode (the edit's, with the removals made before this one) over a square crop round
///    the area: its longer side × 1.8, at least the model's size, inside the picture.
/// 2. The hole: the area at full resolution, widened 6 px of the model's size so the thing's
///    fringe goes too, then feathered 2 px (1 inside).
/// 3. For the model: the crop scaled so its 99.5th percentile outside the hole is 1, clipped,
///    the sRGB curve, at 512; filled; back to light the same way, scaled up.
/// 4. Kept at the model's size as half-float OpenEXR; the hole at up to 1024 px. Renders scale
///    both to the crop and blend the fill in with the hole (`RemovalPatches.apply`).
///
/// The RAW is decoded only at the scale the crop needs to give 512 px (a 2926 px crop on the
/// stump took 869 MB more and a 30 MB file at full resolution). All of it, not only the model's
/// call, takes the gate's heavy turn (`ModelGate`), so it never runs beside matting, and it's
/// metered as one call ("LaMa512 fill") in render.log.
public enum RemovalFill {
    static let model = GatedModel("LaMa512", computeUnits: .cpuAndGPU, kept: false, weight: .heavy)
    /// The model's side.
    static let size = 512
    /// Crop side over the area's longer side.
    static let cropScale = 1.8
    /// Widening and feather, in pixels of the model's size.
    static let widen = 6.0, feather = 2.0
    /// The most the hole's file is across.
    static let holeSide = 1024

    public enum FillError: LocalizedError {
        case emptyArea, cannotRender, badOutput
        public var errorDescription: String? {
            switch self {
            case .emptyArea: return "Nothing is marked to remove."
            case .cannotRender: return "The photo couldn't be read for the fill."
            case .badOutput: return "The fill came back unreadable."
            }
        }
    }

    /// A fill made: the patch for the edit, and its files' bytes for the keeper (the library's
    /// `saveRemoval`). Already in `RemovalPatches` and `DrawnMasks`, so it renders at once.
    public struct Made: Sendable {
        public var patch: RemovalPatch
        public var exr: Data
        public var holePNG: Data?
    }

    /// Fills `area` (8-bit at the reference size, `MaskBrush`'s pixels: over 127 is marked) of
    /// `source`, decoded with `settings` and the removals in it before `removal` (all of them,
    /// when it isn't one).
    public static func fill(_ source: EditRenderer.Source, settings: EditSettings, area: MaskPlane,
                            before removal: Removal.ID? = nil) throws -> Made {
        var s = settings
        if let removal, let i = s.removals.firstIndex(where: { $0.id == removal }) { s.removals = Array(s.removals[..<i]) }
        return try ModelGate.run("LaMa512 fill", .heavy) { try autoreleasepool { try make(source, settings: s, area: area) } }
    }

    private static func make(_ source: EditRenderer.Source, settings: EditSettings, area: MaskPlane) throws -> Made {
        guard area.depth == .uint8, area.width > 0, let box = marked(area) else { throw FillError.emptyArea }
        let (W, H) = (Int(source.size.width.rounded()), Int(source.size.height.rounded()))
        let k = Double(W) / Double(area.width)

        // The crop, top-left origin in the full-resolution decode.
        let longer = max(box.width, box.height) * k
        let side = min(max(Int((longer * cropScale).rounded()), size), W, H)
        let cx = (box.midX) * k, cy = (box.midY) * k
        let left = min(max(Int((cx - Double(side) / 2).rounded()), 0), W - side)
        let top = min(max(Int((cy - Double(side) / 2).rounded()), 0), H - side)
        let model512 = CGRect(x: 0, y: 0, width: size, height: size)

        // The decode over the crop at the model's size only (a little over, then scaled to it):
        // the fill has no more detail than that, so nothing here is at full resolution.
        let decodeScale = min(1, 1.25 * Double(size) / Double(side))
        let decoded = try EditRenderer.decode(source, settings: settings, scale: decodeScale)
        let e = decoded.extent
        let cropRect = RemovalPatch.rect(x: left, y: top, side: side, width: W, in: e)
        let toModel = Double(size) / cropRect.width
        let small = try pixels(decoded.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: toModel, kCIInputAspectRatioKey: 1])
            .cropped(to: model512))
        let before = image(small)

        // The hole over the crop, widened; and feathered: the patch's edge. At most `holeSide`
        // across (its feather is 2 px of the model's size, so it's soft at any size); full
        // resolution took 870 MB more on the stump's 2926 px crop.
        let holeSide = min(side, Self.holeSide)
        let q = Double(holeSide) / Double(side)
        let holeSquare = CGRect(x: 0, y: 0, width: holeSide, height: holeSide)
        let atHole = Double(holeSide) / Double(size)
        let hole = area.image.transformed(by: CGAffineTransform(translationX: -Double(left) / k, y: -Double(H - top - side) / k))
            .transformed(by: CGAffineTransform(scaleX: k * q, y: k * q))
            .cropped(to: holeSquare)
            .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.5])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, (widen * atHole).rounded())])
            .cropped(to: holeSquare)
        let feathered = hole.clampedToExtent().applyingGaussianBlur(sigma: feather * atHole)
            .applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: hole])
            .cropped(to: holeSquare)
        guard let alpha = MaskPlane.eightBit(feathered), let (holeFile, holePNG) = MaskFile.make(alpha) else { throw FillError.cannotRender }
        let down = Double(size) / Double(holeSide)
        let smallAlpha = alpha.image.clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: down, kCIInputAspectRatioKey: 1])
            .cropped(to: model512)
        let smallHole = try pixels(smallAlpha)

        // What the model sees.
        let n = size * size
        let input = try MLMultiArray(shape: [1, 3, NSNumber(value: size), NSNumber(value: size)], dataType: .float32)
        let mask = try MLMultiArray(shape: [1, 1, NSNumber(value: size), NSNumber(value: size)], dataType: .float32)
        let ip = input.dataPointer.bindMemory(to: Float.self, capacity: 3 * n)
        let mp = mask.dataPointer.bindMemory(to: Float.self, capacity: n)
        var outside: [Float] = []
        outside.reserveCapacity(n * 3)
        for i in 0..<n {
            let kept = smallHole[i * 4] <= 20 / 255
            mp[i] = kept ? 1 : 0
            if kept { outside.append(small[i * 4]); outside.append(small[i * 4 + 1]); outside.append(small[i * 4 + 2]) }
        }
        guard !outside.isEmpty else { throw FillError.emptyArea }
        outside.sort()
        let scale = 1 / max(Double(outside[min(Int(Double(outside.count) * 0.995), outside.count - 1)]), 1e-6)
        for i in 0..<n {
            for c in 0..<3 { ip[c * n + i] = encode(Double(small[i * 4 + c]) * scale) }
        }
        let output = try model.predict { _ in
            try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(multiArray: input), "mask": MLFeatureValue(multiArray: mask)])
        }
        guard let filled = output.featureValue(for: "filled")?.multiArrayValue, filled.count == 3 * n else { throw FillError.badOutput }
        let values = MLShapedArray<Float>(converting: filled).scalars

        // Back to light, kept at the model's size: renders scale it to the crop and blend it in
        // with the full-resolution hole (`RemovalPatches.apply`).
        var light = [Float](repeating: 1, count: n * 4)
        for i in 0..<n {
            for c in 0..<3 { light[i * 4 + c] = Float(decode(Double(values[c * n + i])) / scale) }
        }
        let exr = try EditRenderer.context.openEXRRepresentation(of: image(light), options: [:])

        // The ring's light, as renders measure it (`RemovalPatches.apply`).
        let ring = try pixels(RemovalPatches.ringLight(before, ring: RemovalPatches.ring(smallAlpha), over: model512), size: 1)
        let hash = SHA256.hash(data: exr).map { String(format: "%02x", $0) }.joined()
        let made = RemovalPatch(hash: hash, hole: holeFile, x: left, y: top, side: side, width: W,
                                ring: ring.prefix(3).map(Double.init), noise: settings.noise)
        RemovalPatches.shared.add(hash, exr: exr)
        DrawnMasks.shared.add(holeFile, png: holePNG, plane: alpha)
        return Made(patch: made, exr: exr, holePNG: holePNG)
    }

    /// The box of `plane`'s pixels over 127 (pixels, top-left origin), or nil if there are none.
    static func marked(_ plane: MaskPlane) -> CGRect? {
        var (x0, y0, x1, y1) = (plane.width, plane.height, -1, -1)
        plane.data.withUnsafeBytes { (px: UnsafeRawBufferPointer) in
            for y in 0..<plane.height {
                for x in 0..<plane.width where px[y * plane.width + x] > 127 {
                    x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                }
            }
        }
        guard x1 >= x0, y1 >= y0 else { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// `image` over its extent's first `size`×`size` (the model's, by default) as RGBA floats.
    private static func pixels(_ image: CIImage, size: Int = RemovalFill.size) throws -> [Float] {
        let e = image.extent
        guard !e.isInfinite, !e.isEmpty else { throw FillError.cannotRender }
        return EditRenderer.rgbaFloats(image, bounds: CGRect(x: e.minX, y: e.minY, width: Double(size), height: Double(size)),
                                       colorSpace: EditRenderer.linearSRGB)
    }

    /// RGBA floats at the model's size as a picture (linear).
    private static func image(_ px: [Float]) -> CIImage {
        CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: size * 16,
                size: CGSize(width: size, height: size), format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
    }

    /// The sRGB curve, 0…1 in and out (clipped).
    static func encode(_ x: Double) -> Float { Float(SRGB.encode(min(max(x, 0), 1))) }

    /// The sRGB curve undone (clipped to 0…1).
    static func decode(_ y: Double) -> Double { SRGB.decode(min(max(y, 0), 1)) }
}
