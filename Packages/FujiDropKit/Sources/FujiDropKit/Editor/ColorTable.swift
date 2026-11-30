import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// A full-strength 3D colour table, as every look is one (built in, `FilmLook`; imported,
/// `CubeLUT`), applied faded in by an amount after a film-like highlight shoulder.
///
/// The table is built once and never changes with the amount: trilinear interpolation is linear
/// in the table's values, so fading the table toward the identity gives exactly what mixing the
/// picture before and after the full table does, in the table's own colour space. A slider drag
/// mixes two pictures instead of rebuilding and uploading a new table every frame.
public struct ColorTable: @unchecked Sendable {
    /// Points along each side.
    public let size: Int
    /// `size`³ colours as RGBA floats, red fastest, for `CIColorCubeWithColorSpace`.
    let data: Data
    /// The space the table's values are in (gamma-encoded).
    let colorSpace: CGColorSpace
    /// A black-and-white look (toned ones too), so grain stays grey.
    public let isMonochrome: Bool

    /// `table`: `size`³ colours, red fastest. `monochrome`: whether it's a black-and-white look;
    /// nil: when every colour comes out grey.
    init(_ table: [SIMD3<Float>], size: Int, colorSpace: CGColorSpace, monochrome: Bool? = nil) {
        self.size = size
        self.colorSpace = colorSpace
        isMonochrome = monochrome ?? table.allSatisfy { abs($0.x - $0.y) < 0.004 && abs($0.y - $0.z) < 0.004 }
        var rgba = [Float](repeating: 1, count: table.count * 4)
        for (i, c) in table.enumerated() {
            rgba[i * 4] = c.x
            rgba[i * 4 + 1] = c.y
            rgba[i * 4 + 2] = c.z
        }
        data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// The identity colour of each cell of a `size`³ table, red fastest.
    static func cells(_ n: Int) -> [SIMD3<Double>] {
        var out: [SIMD3<Double>] = []
        out.reserveCapacity(n * n * n)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n { out.append(SIMD3(Double(r), Double(g), Double(b)) / Double(n - 1)) }
            }
        }
        return out
    }

    /// `image` through the table at `amount` (0…1).
    ///
    /// - Parameter white: where the brightest value in `image` sits (sRGB-encoded, after the
    ///   tone curve). The table only covers 0…1, so first a film-like shoulder eases the top of
    ///   the range, headroom included, into white instead of clipping it.
    public func apply(to image: CIImage, amount: Double, white: Double = 1) -> CIImage {
        guard amount > 0.001 else { return image }
        let e = image.extent
        let input = Self.shoulder(image, amount: amount, white: white)
        let f = CIFilter.colorCubeWithColorSpace()
        f.inputImage = input
        f.cubeDimension = Float(size)
        f.cubeData = data
        f.colorSpace = colorSpace
        guard let full = f.outputImage?.cropped(to: e) else { return image }
        let k = min(amount, 1)
        guard k < 0.999 else { return full }
        // Mixed as the table's own values are: in its space, the input clamped to 0…1 as the
        // cube clamps it.
        let a = input.matchedFromWorkingSpace(to: colorSpace)?.applyingFilter("CIColorClamp")
        let b = full.matchedFromWorkingSpace(to: colorSpace)
        guard let a, let b else { return full }
        let mixed = EditRenderer.channelMatrix(a, scale: SIMD3(repeating: 1 - k))
            .applyingFilter("CIAdditionCompositing", parameters: [
                kCIInputBackgroundImageKey: EditRenderer.channelMatrix(b, scale: SIMD3(repeating: k)),
            ]).cropped(to: e).settingAlphaOne(in: e)
        return mixed.matchedToWorkingSpace(from: colorSpace)?.cropped(to: e) ?? full
    }

    /// Identity below a knee (lower as `amount` rises: 88 % sRGB at full strength), then the tone
    /// curve's extended-Reinhard shoulder, meeting white at `white`, the brightest value present.
    static func shoulder(_ image: CIImage, amount: Double, white: Double) -> CIImage {
        let knee = 1 - 0.12 * min(max(amount, 0), 1)
        let end = max(white, 1.02)
        guard knee < 0.999 else { return image }
        let samples = EditRenderer.curveSamples { v in ToneCurve.extendedReinhard(v, knee: knee, end: end) }
        return EditRenderer.applyCurve(samples, to: image)
    }
}
