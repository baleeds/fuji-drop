import CoreImage
import Foundation

/// Lens distortion correction, the Detail tool's Distortion (`EditSettings.lensDistortion`), from
/// Lensfun's profiles (`Resources/LensShading.json`, `LensShading.find`). Part of the frame's
/// geometry (`EditRenderer.geometry`): first, before Upright, crop and turns, so everything before
/// it (masks, brushes, removals, faces) stays in the decode's coordinates.
///
/// Lensfun's models give, for a point of the corrected picture at radius r, the radius it's taken
/// from in the photo: r · m(r), with r = 1 at half the calibration's shorter side:
///   ptlens: m = a·r³ + b·r² + c·r + 1 − a − b − c;  poly3: m = 1 − k1 + k1·r²;  poly5: m = 1 + k1·r² + k2·r⁴.
/// Checked against Lensfun (lensfunpy) on the X-T1 and the XF 23mm, Dec 21. Between measured focal
/// lengths m blends linearly. Then the picture is scaled just enough that no edge is left empty
/// (`Warp.scale`), as Lensfun's auto scale does.
///
/// The profile is kept with the edit (`EditSettings.distortionProfile`), so an edit renders the same
/// everywhere (exports, thumbnails: no photo needed) and always (a newer database changes nothing).
public enum LensDistortion {
    /// Lensfun's distortion models, as `tools/lensfun-export.py` numbers them.
    enum Model: Int { case ptlens = 0, poly3 = 1, poly5 = 2 }

    /// One photo's distortion: its lens's at its focal length (one measured focal length, or two
    /// blended), and how its frame's radius reads in the calibration's.
    public struct Profile: Codable, Hashable, Sendable {
        struct Term: Codable, Hashable, Sendable {
            var model: Int, weight: Double, k1: Double, k2: Double, k3: Double

            /// The radius factor m(r).
            func m(_ r: Double) -> Double {
                switch Model(rawValue: model) {
                case .ptlens: return k1 * r * r * r + k2 * r * r + k3 * r + 1 - k1 - k2 - k3
                case .poly3: return 1 - k1 + k1 * r * r
                case .poly5: return 1 + k1 * r * r + k2 * r * r * r * r
                case nil: return 1
                }
            }
        }
        var terms: [Term]
        /// The calibration's r (by half its shorter side) at the frame's corner (its half-diagonal
        /// 1): √(1 + aspect²) on the same sensor, scaled by the crop factors on another.
        var radius: Double

        /// The blended factor at the calibration's `r`.
        func m(_ r: Double) -> Double { terms.reduce(0) { $0 + $1.weight * $1.m(r) } }
    }

    /// The profile for `lens` at `focal` mm on a camera by `maker` whose 35 mm-equivalent focal
    /// length is `focal35`; nil for a lens without one.
    static func profile(lens: String?, maker: String? = nil, focal: Double?, focal35: Double? = nil) -> Profile? {
        let bodyCrop = LensShading.crop(focal: focal, focal35: focal35)
        guard let found = LensShading.find(lens, maker: maker, crop: bodyCrop, having: { $0.distortion != nil }) else { return nil }
        let rows = found.distortion!.filter { $0.count == 5 }
        guard !rows.isEmpty else { return nil }
        let terms = LensShading.bracket(focal ?? rows[0][0], in: rows.map { $0[0] }, log: false).compactMap { f, w -> Profile.Term? in
            rows.first { $0[0] == f }.map { .init(model: Int($0[1]), weight: w, k1: $0[2], k2: $0[3], k3: $0[4]) }
        }
        guard let scale = LensShading.sensorScale(lens: found.crop, body: bodyCrop) else { return nil }
        return Profile(terms: terms, radius: (1 + found.aspect * found.aspect).squareRoot() * scale)
    }

    /// The correction on one frame (`extent`, any scale) at an amount: where each point of the
    /// corrected picture is taken from, and back.
    public struct Warp: Sendable {
        let profile: Profile
        let amount: Double
        let centre: CGPoint
        let halfDiagonal: Double
        /// The corrected picture enlarged by this, about its centre, so no edge is left empty.
        let scale: Double

        /// Nil when the edit corrects nothing.
        public init?(settings s: EditSettings, extent: CGRect) {
            guard s.usesLensDistortion, let profile = s.distortionProfile else { return nil }
            self.init(profile: profile, amount: s.lensDistortion, extent: extent)
        }

        /// `scale` nil: enough that no edge is left empty (`fill`).
        init?(profile: Profile, amount: Double, extent e: CGRect, scale: Double? = nil) {
            guard e.width > 1, e.height > 1, !e.isInfinite else { return nil }
            let amount = min(max(amount, 0), 1)
            let centre = CGPoint(x: e.midX, y: e.midY), halfDiagonal = hypot(e.width, e.height) / 2
            self.init(profile: profile, amount: amount, centre: centre, halfDiagonal: halfDiagonal,
                      scale: scale ?? Self.fill(profile: profile, amount: amount, aspect: e.width / e.height))
        }

        private init(profile: Profile, amount: Double, centre: CGPoint, halfDiagonal: Double, scale: Double) {
            (self.profile, self.amount, self.centre, self.halfDiagonal, self.scale) = (profile, amount, centre, halfDiagonal, scale)
        }

        /// The factor at `radius` pixels from the centre (corrected, before `scale`).
        func factor(_ radius: Double) -> Double {
            1 + amount * (profile.m(radius / halfDiagonal * profile.radius) - 1)
        }

        /// Where the corrected picture's `p` is taken from in the photo.
        public func source(_ p: CGPoint) -> CGPoint {
            let d = CGPoint(x: (p.x - centre.x) / scale, y: (p.y - centre.y) / scale)
            let f = factor(hypot(d.x, d.y))
            return CGPoint(x: centre.x + d.x * f, y: centre.y + d.y * f)
        }

        /// Where the photo's `q` shows in the corrected picture (`source` undone).
        public func output(_ q: CGPoint) -> CGPoint {
            let s = CGPoint(x: q.x - centre.x, y: q.y - centre.y)
            var d = s
            for _ in 0..<12 {
                let f = factor(hypot(d.x, d.y))
                d = CGPoint(x: s.x / f, y: s.y / f)
            }
            return CGPoint(x: centre.x + d.x * scale, y: centre.y + d.y * scale)
        }

        /// The least enlargement, between 1/2 and 2, with every edge point taken from inside the
        /// photo (a ten-thousandth of its half-diagonal of slack). It depends on the frame's shape
        /// alone, so it's worked out once per profile, amount and shape (an edit's every render and
        /// every point drawn ask again).
        private static func fill(profile: Profile, amount: Double, aspect: Double) -> Double {
            let key = FillKey(profile: profile, amount: amount, aspect: aspect)
            fillLock.lock()
            defer { fillLock.unlock() }
            if let known = fills[key] { return known }
            let e = CGRect(x: -aspect, y: -1, width: 2 * aspect, height: 2)
            let halfDiagonal = hypot(aspect, 1)
            let edge = edgePoints(of: e, steps: 48), inside = e.insetBy(dx: -1e-4 * halfDiagonal, dy: -1e-4 * halfDiagonal)
            func fits(_ s: Double) -> Bool {
                let w = Warp(profile: profile, amount: amount, centre: .zero, halfDiagonal: halfDiagonal, scale: s)
                return edge.allSatisfy { inside.contains(w.source($0)) }
            }
            var (lo, hi) = (0.5, 2.0)
            if fits(hi) {
                for _ in 0..<24 {  // to a ten-millionth
                    let mid = (lo + hi) / 2
                    if fits(mid) { hi = mid } else { lo = mid }
                }
            }
            if fills.count > 64 { fills.removeAll() }
            fills[key] = hi
            return hi
        }

        private struct FillKey: Hashable {
            let profile: Profile, amount: Double, aspect: Double
        }
        private static let fillLock = NSLock()
        nonisolated(unsafe) private static var fills: [FillKey: Double] = [:]

        /// `steps` + 1 points along each of `rect`'s edges.
        static func edgePoints(of rect: CGRect, steps n: Int) -> [CGPoint] {
            (0...n).flatMap { i -> [CGPoint] in
                let t = Double(i) / Double(n)
                let x = rect.minX + t * rect.width, y = rect.minY + t * rect.height
                return [CGPoint(x: x, y: rect.minY), CGPoint(x: x, y: rect.maxY), CGPoint(x: rect.minX, y: y), CGPoint(x: rect.maxX, y: y)]
            }
        }

        /// `image` corrected: the same extent, each pixel taken from `source` (bilinear).
        public func apply(_ image: CIImage) -> CIImage {
            let e = image.extent
            // A stored profile has one measured focal length or two blended (the kernel's two terms).
            guard let kernel = LensDistortion.kernel, profile.terms.count <= 2 else { return image }
            func term(_ i: Int) -> (CIVector, Double) {
                guard i < profile.terms.count else { return (CIVector(x: 0, y: 0, z: 0, w: 0), 0) }
                let t = profile.terms[i]
                return (CIVector(x: CGFloat(t.model), y: t.k1, z: t.k2, w: t.k3), t.weight)
            }
            let (a, wa) = term(0), (b, wb) = term(1)
            let warp = self
            let out = kernel.apply(extent: e, roiCallback: { _, rect in warp.sourceRect(of: rect) }, arguments: [
                image.clampedToExtent(), CIVector(x: centre.x, y: centre.y), profile.radius / halfDiagonal, 1 / scale,
                a, b, CIVector(x: wa, y: wb), amount,
            ])
            return out?.cropped(to: e) ?? image
        }

        /// The part of the photo `rect` of the corrected picture is taken from (its edges' sources,
        /// and a little more for the bilinear sampling).
        func sourceRect(of rect: CGRect) -> CGRect {
            guard !rect.isInfinite, !rect.isEmpty else { return rect }
            let points = Self.edgePoints(of: rect, steps: 8).map(source)
            let xs = points.map(\.x), ys = points.map(\.y)
            let (x0, x1, y0, y1) = (xs.min()!, xs.max()!, ys.min()!, ys.max()!)
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).insetBy(dx: -3, dy: -3)
        }
    }

    static let kernel = MetalKernels.generalKernels(source, label: "Lens distortion")["lensDistortion"]

    static let source = """
        #include <CoreImage/CoreImage.h>
        using namespace metal;

        // Lensfun's radius factor: t = (model, k1, k2, k3), model 0 ptlens, 1 poly3, 2 poly5.
        float ldFactor(float4 t, float r) {
            if (t.x < 0.5) return ((t.y * r + t.z) * r + t.w) * r + 1.0 - t.y - t.z - t.w;
            if (t.x < 1.5) return 1.0 - t.y + t.y * r * r;
            float r2 = r * r;
            return 1.0 + t.y * r2 + t.z * r2 * r2;
        }

        // Each pixel of the corrected picture from where the lens put it: its offset from the
        // centre, unscaled, times the blended factor at its radius (`norm`: the calibration's r
        // per pixel).
        [[stitchable]] float4 lensDistortion(coreimage::sampler src, float2 centre, float norm, float invScale,
                                             float4 a, float4 b, float2 w, float amount, coreimage::destination dest) {
            float2 d = (dest.coord() - centre) * invScale;
            float r = length(d) * norm;
            float m = w.x * ldFactor(a, r) + w.y * ldFactor(b, r);
            float f = 1.0 + amount * (m - 1.0);
            return src.sample(src.transform(centre + d * f));
        }
        """
}
