import CoreImage
import Foundation

/// Where Lens Blur blurs, from the photo's depth (`EditMasks.depth`; docs/depth-spike.md): each
/// point's blur is its distance in depth from the focus plane, times a scale the defocus map's
/// readings set. The defocus map reads blur from edges, so soft texture (a knit, fur) reads as
/// out of focus and flat areas are guessed from what's near; the depth has neither fault, and
/// falls off smoothly behind the subject.
///
/// - **The focus plane** is the Subject's median depth; without a Subject, the median depth of
///   what the defocus map reads as in focus. **In focus** is the depth that spans (most of the
///   Subject's, or of what reads in focus; at most `mostInFocus`): sharp, all of it, so the people
///   in a group, or a face a little nearer than a shoulder, aren't blurred. Blur starts past it.
/// - **The scale** (σ per unit of depth) is the median of the defocus map's σ over the distance
///   in depth past what's in focus, outside the subject where that's well away.
/// - **The Subject is in focus**, all of it: the owner picked it, and its own depth varies (a
///   head further back than the dogs in front; on DSCF2821 blurring by it cut across a face).
///   Its blur is none, laid over the rest's by the Subject's matte, as the gather is (`LensBlur`).
/// - **At the subject's edge** the depth (518 × 392, stretched) is a few picture pixels soft, so
///   the background would take some of the subject's depth there and stay sharp in a ring round
///   it. So the rest's depth is read only `edgeReach` outside the matte and filled in from there.
enum DepthBlur {
    /// The rest's depth is read where the Subject's matte is under this (and `edgeReach` from it).
    static let sureOutside: Float = 0.1
    /// The scale is read where the depth is at least this far from the focus plane (of the
    /// photo's 0…1), and needs `leastReadings` of the picture there.
    static let farEnough: Float = 0.15, leastReadings = 0.02
    /// How far (pixels of the depth) the depth's edge is soft: the rest's depth is read this far
    /// outside the matte.
    static let edgeReach = 3
    /// The share of the in-focus samples whose depth spans what's in focus, and the most that span
    /// is (of the photo's 0…1 depth).
    static let inFocusShare = 0.9, mostInFocus: Float = 0.1
    /// Without a Subject, in focus is where the defocus map's σ is under this (px at 1500).
    static let inFocus: Float = 0.6

    /// The blur map over `extent` (σ / `DefocusMap.sigmaMax`, as `DefocusMap.image` gives it):
    /// from `depth` (`EditMasks.depth`), `matte` (the Subject's, any size; nil without one) and
    /// `measured` (the defocus map over `extent`). Nil when the depth can't place a focus plane
    /// or a scale: Lens Blur uses the defocus map as it is.
    static func image(depth: CIImage, matte: CIImage?, measured: CIImage, extent e: CGRect) -> CIImage? {
        let w = Int(depth.extent.width), h = Int(depth.extent.height)
        guard w >= 8, h >= 8, !e.isEmpty, !e.isInfinite else { return nil }
        let d = DefocusMap.Plane(sampling: depth, width: w, height: h).v
        let sigma = DefocusMap.Plane(sampling: measured, width: w, height: h).v
        let m = matte.map { DefocusMap.Plane(sampling: $0, width: w, height: h).v }
        guard let sigmas = sigmas(depth: d, matte: m, measured: sigma, width: w, height: h) else { return nil }

        func laid(_ v: [Float]) -> CIImage {
            enlarged(EditRenderer.lumaImage(v, width: w, height: h), over: e)
        }
        let rest = laid(sigmas.rest)
        guard let near = sigmas.near, let matte else { return rest }
        let over = enlarged(matte, over: e)
        return laid(near).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: rest, kCIInputMaskImageKey: over,
        ]).cropped(to: e)
    }

    /// The blur (σ / its most) at the depth's size: the rest's (filled in over the subject), and
    /// the subject's (none) when there's a matte. Nil without a focus plane or scale.
    static func sigmas(depth d: [Float], matte m: [Float]?, measured sigma: [Float], width w: Int, height h: Int)
        -> (rest: [Float], near: [Float]?)? {
        let n = w * h
        let sigmaMax = DefocusMap.sigmaMax
        // The focus plane.
        let focusSamples: [Float]
        if let m {
            focusSamples = (0..<n).filter { m[$0] > 0.5 }.map { d[$0] }
        } else {
            focusSamples = (0..<n).filter { sigma[$0] * sigmaMax < inFocus }.map { d[$0] }
        }
        guard focusSamples.count >= max(16, n / 200) else { return nil }
        let focus = median(focusSamples)
        let spread = focusSamples.map { abs($0 - focus) }.sorted()
        let inFocusDepth = min(spread[min(Int(Double(spread.count) * inFocusShare), spread.count - 1)], mostInFocus)
        func away(_ depth: Float) -> Float { max(abs(depth - focus) - inFocusDepth, 0) }

        // The rest's depth, read `edgeReach` outside the matte (where the depth's stretched edge
        // has none of the subject's), filled in over the subject.
        let rest = m.map { m in filled(d, known: shrunk(m.map { $0 < sureOutside }, by: edgeReach, width: w, height: h),
                                       width: w, height: h) } ?? d

        // The scale, from the rest, where it's well away from the focus plane.
        let ratios = (0..<n).compactMap { i -> Float? in
            if let m, m[i] >= sureOutside { return nil }
            let a = away(rest[i])
            return a >= farEnough ? sigma[i] / a : nil
        }
        guard Double(ratios.count) >= leastReadings * Double(n) else { return nil }
        let scale = median(ratios)
        func blur(_ v: [Float]) -> [Float] { v.map { min(away($0) * scale, 1) } }
        return (blur(rest), m == nil ? nil : [Float](repeating: 0, count: n))
    }

    static func median(_ v: [Float]) -> Float {
        let s = v.sorted()
        return s[s.count / 2]
    }

    /// `v` where `known`, and elsewhere filled in from the nearest known values: ring by ring
    /// outward, each pixel the mean of its known neighbours (8). As it is when nothing's known.
    static func filled(_ v: [Float], known: [Bool], width w: Int, height h: Int) -> [Float] {
        guard known.contains(true), known.contains(false) else { return v }
        var out = v, done = known
        func neighbours(_ i: Int, _ body: (Int) -> Void) {
            let x = i % w, y = i / w
            for dy in -1...1 {
                let yy = y + dy
                guard yy >= 0, yy < h else { continue }
                for dx in -1...1 where dx != 0 || dy != 0 {
                    let xx = x + dx
                    if xx >= 0, xx < w { body(yy * w + xx) }
                }
            }
        }
        var ring = (0..<(w * h)).filter { i in
            guard !done[i] else { return false }
            var next = false
            neighbours(i) { if done[$0] { next = true } }
            return next
        }
        while !ring.isEmpty {
            let values = ring.map { i -> Float in
                var s: Float = 0, c: Float = 0
                neighbours(i) { if done[$0] { s += out[$0]; c += 1 } }
                return s / c
            }
            for (i, value) in zip(ring, values) { out[i] = value; done[i] = true }
            var next: [Int] = []
            for i in ring {
                neighbours(i) { j in
                    if !done[j] { done[j] = true; next.append(j) }
                }
            }
            // Marked so each is listed once; unmarked again to be filled from this ring.
            for j in next { done[j] = false }
            ring = next
        }
        return out
    }

    /// `known` shrunk by `r` pixels: a pixel stays known only if every one within `r` (a square) is.
    static func shrunk(_ known: [Bool], by r: Int, width w: Int, height h: Int) -> [Bool] {
        guard r > 0 else { return known }
        // Separable: rows, then columns.
        var rows = known
        for y in 0..<h {
            for x in 0..<w where known[y * w + x] {
                for xx in max(0, x - r)...min(w - 1, x + r) where !known[y * w + xx] { rows[y * w + x] = false; break }
            }
        }
        var out = rows
        for y in 0..<h {
            for x in 0..<w where rows[y * w + x] {
                for yy in max(0, y - r)...min(h - 1, y + r) where !rows[yy * w + x] { out[y * w + x] = false; break }
            }
        }
        return out
    }

    /// `image` stretched smoothly over `e` (bilinear), its edges extended.
    static func enlarged(_ image: CIImage, over e: CGRect) -> CIImage {
        let m = image.extent
        return image.transformed(by: CGAffineTransform(translationX: -m.minX, y: -m.minY))
            .clampedToExtent().samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: e.width / m.width, y: e.height / m.height))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            .cropped(to: e)
    }
}
