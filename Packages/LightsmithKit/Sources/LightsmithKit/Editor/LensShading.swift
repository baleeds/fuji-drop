import CoreImage
import Foundation

/// Lens shading (vignetting) correction, the Detail tool's Vignetting (`EditSettings.lensShading`),
/// from Lensfun's profiles (`Resources/LensShading.json`, made by `tools/lensfun-export.py`; the
/// same file has the distortion `LensDistortion` corrects).
/// Lensfun's "pa" model: the lens darkens the light at radius r (0 at the centre, 1 at the corner
/// of its calibration's sensor) by 1 + k1·r² + k2·r⁴ + k3·r⁶, so the correction multiplies by its
/// reciprocal. Between measured apertures and focal lengths the gains blend (in log gain; apertures
/// by stops). On a sensor of another size the radius is scaled by the two crop factors.
///
/// Dec 20: on the X-T1's XF 23mm at f/2 the still life's wall went from 1.44 stops darker at the
/// edge than the centre to 0.30 (the iPhone's: 0.38). Learning a lens's shading from a library of
/// photos was tried and failed (about half Lensfun's falloff, depending on the method's tuning).
///
/// The database is CC BY-SA 3.0 (`LENSFUN_LICENSE.txt`): it's credited, and stays under that
/// licence.
public enum LensShading {
    /// One Lensfun lens on one sensor size: its calibration's crop factor and aspect ratio (long
    /// over short side), and what was measured.
    struct Lens: Decodable {
        let maker: String, model: String, crop: Double, aspect: Double
        /// [focal mm, f-number, k1, k2, k3], sorted by focal length then aperture.
        let vignetting: [[Double]]?
        /// [focal mm, model, k1, k2, k3] (`LensDistortion.Model`), sorted by focal length.
        let distortion: [[Double]]?
    }

    private struct Database: Decodable { let lenses: [Lens] }

    /// The lenses by `key` of their model name (and of maker + model).
    static let lenses: [String: [Lens]] = {
        guard let url = Bundle.module.url(forResource: "LensShading", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let db = try? JSONDecoder().decode(Database.self, from: data) else { return [:] }
        var byKey: [String: [Lens]] = [:]
        for lens in db.lenses {
            byKey[key(lens.model), default: []].append(lens)
            let full = key(lens.maker + lens.model)
            if full != key(lens.model) { byKey[full, default: []].append(lens) }
        }
        return byKey
    }()

    /// A lens name for matching: lower case, letters, digits and points only ("XF23mmF2 R WR" →
    /// "xf23mmf2rwr", "EF 50mm f/1.8 STM" → "ef50mmf1.8stm").
    static func key(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "." }.map(Character.init))
    }

    /// The lenses named `lens` (the EXIF lens model) that have `data`: the calibration made on
    /// the sensor nearest `crop` first, else the camera `maker`'s.
    static func find(_ lens: String?, maker: String?, crop: Double?, having data: (Lens) -> Bool) -> Lens? {
        guard let lens else { return nil }
        let candidates = (lenses[key(lens)] ?? maker.flatMap { lenses[key($0 + lens)] } ?? []).filter(data)
        if let crop, crop > 0 {
            return candidates.min { abs(log($0.crop / crop)) < abs(log($1.crop / crop)) }
        }
        let makerKey = maker.map { String(key($0).prefix(4)) }
        return candidates.first { lens in makerKey.map { key(lens.maker).hasPrefix($0) } ?? false } ?? candidates.first
    }

    /// A camera's crop factor from its 35 mm-equivalent focal length; nil if either is unknown.
    static func crop(focal: Double?, focal35: Double?) -> Double? {
        guard let focal, focal > 0, let focal35, focal35 > 0 else { return nil }
        return focal35 / focal
    }

    /// The correction for one frame: a blend of measured profiles' gains, at the radius scaled
    /// for the sensor.
    public struct Correction: Codable, Sendable, Hashable {
        struct Term: Codable, Sendable, Hashable {
            let weight: Double, k: SIMD3<Double>
        }
        let terms: [Term]
        /// The frame's radius in the calibration's (its crop factor over the frame's).
        let scale: Double

        /// The full gain at radius `r` (0 centre, 1 the frame's corner).
        public func gain(at r: Double) -> Double {
            let r2 = (r * scale) * (r * scale)
            return exp(terms.reduce(0) { sum, t in
                sum - t.weight * log(max(1 + t.k.x * r2 + t.k.y * r2 * r2 + t.k.z * r2 * r2 * r2, 0.05))
            })
        }

        /// `image` (linear light over the whole frame, any scale) with `amount` (0…1) of the lens's
        /// shading taken out: the gain raised to `amount`, so 0.5 is half the stops (negative puts
        /// it back: `EditRenderer.approximate`).
        public func apply(_ image: CIImage, amount: Double) -> CIImage {
            let e = image.extent
            guard abs(amount) > 0.001, e.width > 1, e.height > 1, !e.isInfinite else { return image }
            let gw = 128, gh = max(2, Int((128 * e.height / e.width).rounded()))
            let gains = map(amount: amount, width: gw, height: gh)
                .clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: e.width / Double(gw), y: e.height / Double(gh)))
                .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
                .cropped(to: e)
            return gains.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: image])
        }

        /// A small map of the gain, sampled at its texels' centres, to be stretched over the frame
        /// (bilinear between them: the gain is smooth). The last one made is kept: each render of
        /// the same photo asks again, and the same image lets Core Image keep what it made from it.
        private func map(amount: Double, width gw: Int, height gh: Int) -> CIImage {
            let key = MapKey(correction: self, amount: amount, width: gw, height: gh)
            Self.mapLock.lock()
            defer { Self.mapLock.unlock() }
            if let last = Self.lastMap, last.key == key { return last.image }
            let half = hypot(Double(gw), Double(gh)) / 2
            var values = [Float](repeating: 1, count: gw * gh)
            for y in 0..<gh {
                for x in 0..<gw {
                    let r = hypot(Double(x) + 0.5 - Double(gw) / 2, Double(y) + 0.5 - Double(gh) / 2) / half
                    values[y * gw + x] = Float(pow(gain(at: r), amount))
                }
            }
            let image = EditRenderer.lumaImage(values, width: gw, height: gh)
            Self.lastMap = (key, image)
            return image
        }

        private struct MapKey: Equatable {
            let correction: Correction, amount: Double, width: Int, height: Int
        }
        private static let mapLock = NSLock()
        nonisolated(unsafe) private static var lastMap: (key: MapKey, image: CIImage)?
    }

    /// The correction for `lens` at `focal` mm and f/`aperture` on a camera by `maker` whose
    /// 35 mm-equivalent focal length is `focal35`; nil for a lens without a profile.
    static func correction(lens: String?, maker: String? = nil, focal: Double?, focal35: Double? = nil, aperture: Double?) -> Correction? {
        guard let aperture, aperture > 0 else { return nil }
        let bodyCrop = crop(focal: focal, focal35: focal35)
        guard let profile = find(lens, maker: maker, crop: bodyCrop, having: { $0.vignetting != nil }) else { return nil }

        let byFocal = Dictionary(grouping: profile.vignetting!.filter { $0.count == 5 }, by: { $0[0] })
        let focals = byFocal.keys.sorted()
        guard !focals.isEmpty else { return nil }
        // The two measured focal lengths round the frame's (linearly), each's two apertures round
        // its (by stops); outside the measured range, the nearest.
        var terms: [Correction.Term] = []
        for (focalLength, weight) in bracket(focal ?? focals[0], in: focals, log: false) {
            let rows = byFocal[focalLength]!
            for (a, w) in bracket(aperture, in: rows.map { $0[1] }, log: true) {
                guard let row = rows.first(where: { $0[1] == a }) else { continue }
                terms.append(.init(weight: weight * w, k: SIMD3(row[2], row[3], row[4])))
            }
        }
        // The frame's sensor: its crop factor from the 35 mm-equivalent focal length; the
        // calibration's if unknown, about the same, or implausible.
        guard let scale = sensorScale(lens: profile.crop, body: bodyCrop) else { return nil }
        return Correction(terms: terms, scale: scale)
    }

    /// The frame's radius in its calibration's, both by the half-diagonal: the lens's crop
    /// factor over the frame's; 1 if the frame's is unknown, about the same, or implausible. Nil
    /// for a frame bigger than the calibration's (a full frame on an APS-C profile): its corners
    /// are past what was measured, where the polynomials run away.
    static func sensorScale(lens: Double, body: Double?) -> Double? {
        guard let body, body > 0.5 * lens, body < 2 * lens, abs(body / lens - 1) > 0.05 else { return 1 }
        return body > lens ? lens / body : nil
    }

    /// `x`'s two neighbours in `values` and their weights; the nearest end alone (weight 1)
    /// outside them, and on a value itself. By ratios when `log`.
    static func bracket(_ x: Double, in values: [Double], log: Bool) -> [(Double, Double)] {
        let values = Array(Set(values)).sorted()
        guard let first = values.first, let last = values.last else { return [] }
        if x <= first { return [(first, 1)] }
        if x >= last { return [(last, 1)] }
        let i = values.firstIndex { $0 >= x }!
        let (lo, hi) = (values[i - 1], values[i])
        let t = log ? Foundation.log(x / lo) / Foundation.log(hi / lo) : (x - lo) / (hi - lo)
        return [(lo, 1 - t), (hi, t)].filter { $0.1 > 1e-6 }
    }

    /// Whether a file's shading is ours to correct: a camera's RAW, or a DNG we wrote (a merge,
    /// a single save). Other DNGs (phones', some cameras') carry their own correction, which their
    /// decode may already apply.
    static func corrects(_ url: URL, software: String?) -> Bool {
        url.pathExtension.lowercased() != "dng" || DNGWriter.isOurs(software: software)
    }
}
