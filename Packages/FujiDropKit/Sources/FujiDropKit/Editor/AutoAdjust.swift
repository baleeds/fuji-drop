import CoreImage
import Foundation

/// Auto's tunable constants (`docs/AUTO-PLAN.md`), in one place.
public enum AutoTuning {
    /// How far Auto may move each value from where an edit opens (slider units are −1…1).
    /// Highlights only ever goes down, Shadows only up.
    public static let exposureCap = 2.5
    public static let highlightsRange = -0.70...0
    public static let shadowsRange = 0...0.60
    public static let vibranceRange = -0.20...0.25
    /// White balance: in mireds from as-shot, and tint units.
    public static let temperatureCapMireds = 150.0
    public static let tintCap = 30.0
    /// Vibrance Auto starts from (owner: Neutral lacks colour; settled on +6).
    public static let vibranceStart = 0.06
    /// From the owner's edits (medians; `AutoFitDataTests` dumps what they were fitted on).
    public static let targets = AutoAdjust.Targets(highlights: -0.19, shadows: 0.20, skin: 79, exposureBias: 0.5, brightEnd: 95)
    /// Faces whose centre is this close to the frame's edge (fraction of each side) don't set
    /// exposure: usually people cut off at the edge, not the subject (DSCF4431).
    public static let faceEdgeMargin = 0.08
}

/// Auto (`docs/AUTO-PLAN.md`): solves the editor's own sliders for a photo (Exposure,
/// Highlights, Shadows, white balance, Vibrance), seen through the edit's stock. It writes slider
/// values, so an Auto edit is an ordinary edit; everything else in the edit is kept.
///
/// A1: Highlights and Shadows at the owner's style, Exposure solved from the lightest face's
/// skin or the bright end (`Targets`), Vibrance at its start; white balance kept as the edit
/// has it.
public enum AutoAdjust {
    /// What Auto sets.
    public struct Values: Equatable, Sendable {
        /// Stops on top of the edit's base exposure.
        public var exposure: Double = 0
        public var highlights: Double = 0
        public var shadows: Double = 0
        public var vibrance: Double = 0
        /// Nil: as shot.
        public var temperature: Double?
        public var tint: Double?

        public init() {}

        public init(_ s: EditSettings) {
            exposure = s.exposure
            highlights = s.highlights
            shadows = s.shadows
            vibrance = s.vibrance
            temperature = s.temperature
            tint = s.tint
        }

        /// `s` with these values, everything else kept.
        public func applied(to s: EditSettings) -> EditSettings {
            var s = s
            (s.exposure, s.highlights, s.shadows, s.vibrance) = (exposure, highlights, shadows, vibrance)
            (s.temperature, s.tint) = (temperature, tint)
            return s
        }

        /// Within Auto's caps (`AutoTuning`), white balance measured from the as-shot values.
        public func limited(asShotTemperature: Double, asShotTint: Double) -> Values {
            let t = AutoTuning.self
            var v = self
            v.exposure = clamp(exposure, -t.exposureCap...t.exposureCap)
            v.highlights = clamp(highlights, t.highlightsRange)
            v.shadows = clamp(shadows, t.shadowsRange)
            v.vibrance = clamp(vibrance, t.vibranceRange)
            if let k = temperature {
                let asShot = 1e6 / asShotTemperature
                let mireds = clamp(1e6 / k, (asShot - t.temperatureCapMireds)...(asShot + t.temperatureCapMireds))
                v.temperature = 1e6 / max(mireds, 20)
            }
            if let tint { v.tint = clamp(tint, (asShotTint - t.tintCap)...(asShotTint + t.tintCap)) }
            return v
        }

        private func clamp(_ x: Double, _ r: ClosedRange<Double>) -> Double { min(max(x, r.lowerBound), r.upperBound) }
    }

    /// What Auto chose, and why (for the contact sheets and, later, the editor).
    public struct Result: Sendable {
        public let values: Values
        /// One line per decision, e.g. "exposure +0.79: lightest face's skin to 79 (2 faces)".
        public let notes: [String]
        /// The edit Auto was run on.
        let edit: EditSettings
        /// The edit with Auto's values.
        public var settings: EditSettings { values.applied(to: edit) }
    }

    /// What Auto aims for (`docs/AUTO-PLAN.md`, A1), from the owner's 17 Neutral edits. Luma
    /// is as the waveform shows it (Rec.709 of the picture, 0–100).
    public struct Targets: Sendable, Equatable {
        /// The owner's Highlights and Shadows in good light: their style, not a fix (they set
        /// about these on nearly every photo, clipped or not; nothing measured predicted more).
        public var highlights: Double
        public var shadows: Double
        /// With a face: the lightest face's skin (95th percentile) goes to this, in soft light.
        public var skin: Double
        /// Without one: halfway between `exposureBias` (the owner's usual push over the start)
        /// and the exposure that puts the bright end (99th percentile) at `brightEnd`.
        public var exposureBias: Double
        public var brightEnd: Double
        public init(highlights: Double, shadows: Double, skin: Double, exposureBias: Double, brightEnd: Double) {
            (self.highlights, self.shadows, self.skin, self.exposureBias, self.brightEnd) = (highlights, shadows, skin, exposureBias, brightEnd)
        }
    }

    /// One trial's measurements, in luma as `Targets` has them.
    public struct Stats: Sendable {
        /// 99th percentile of the lightly blurred luma (a glint doesn't count).
        public let brightEnd: Double
        /// Each face's skin, 95th percentile.
        public let skin: [Double]
        public var brightestSkin: Double? { skin.max() }
    }

    /// Auto for `settings` (its stock, crop, masks and everything Auto doesn't set are kept).
    /// Solved from scratch each time, on Neutral with nothing else applied (`docs/AUTO-PLAN.md`:
    /// stocks shouldn't need their own values); the values Auto sets are ignored as given.
    /// `faces`: the editor's, if it has already found them (`EditMasks.faces`), so the face
    /// models don't run twice.
    public static func solve(_ source: EditRenderer.Source, settings: EditSettings, faces: FaceParts? = nil,
                             targets: Targets = AutoTuning.targets) throws -> Result {
        try Scene(source, settings: settings, faces: faces).solve(targets: targets, settings: settings)
    }

    /// One photo prepared for solving: a small linear decode on Neutral with nothing applied,
    /// its analysis (for Highlights and Shadows' local part) and the face models' skin. Trials
    /// go through the real renderer (`EditRenderer.finish`), exposure by `approximate`.
    public final class Scene {
        /// Faces with fewer skin pixels than this at the trial size don't count.
        static let minSkinPixels = 12
        let source: EditRenderer.Source
        /// What was decoded: Neutral, the edit's base exposure, white balance and noise.
        let base: EditSettings
        /// At `EditAnalysis.longEdge`, held in memory (the RAW decode is lazy and the shared
        /// context caches nothing: without this every trial would decode the RAW again).
        let decoded: CIImage
        let analysis: EditAnalysis
        let width: Int, height: Int
        /// Skin (0…1) at the trial size, row 0 at the top, and the faces that count there.
        let skin: [Float]
        let faces: [CGRect]

        /// `faces`: measured at `EditAnalysis.decodeLongEdge`, as `EditMasks` does; nil to measure.
        public init(_ source: EditRenderer.Source, settings: EditSettings, faces given: FaceParts? = nil) throws {
            self.source = source
            var b = EditSettings()
            b.baseExposure = settings.baseExposure
            (b.temperature, b.tint, b.noise) = (settings.temperature, settings.tint, settings.noise)
            base = b
            let full = Self.held(try EditRenderer.decode(source, settings: b,
                                                         scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge)))
            // The analysis (CPU) and the face models (Neural Engine) side by side.
            final class Measured: @unchecked Sendable { var analysis: EditAnalysis?; var faces: FaceParts? }
            let measured = Measured()
            measured.faces = given
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                if i == 0 {
                    measured.analysis = EditAnalysis.analyze(decoded: full, settings: b)
                } else if given == nil,
                          let cg = EditRenderer.context.createCGImage(full, from: full.extent, format: .RGBA8, colorSpace: SRGB.space) {
                    measured.faces = try? FaceParts.measure(cg)
                }
            }
            analysis = measured.analysis!
            let k = EditAnalysis.longEdge / max(full.extent.width, full.extent.height)
            decoded = Self.held(full.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1]))
            let e = decoded.extent.integral
            (width, height) = (Int(e.width), Int(e.height))
            var grid = [Float](repeating: 0, count: width * height)
            var boxes: [CGRect] = []
            if let parts = measured.faces, let mask = parts.mask(.skin) {
                EditRenderer.context.render(mask.transformed(by: CGAffineTransform(scaleX: k, y: k)), toBitmap: &grid,
                                            rowBytes: width * 4, bounds: e, format: .Rf, colorSpace: nil)
                let m = AutoTuning.faceEdgeMargin
                for f in parts.faces {
                    let cx = f.bounds.midX / full.extent.width, cy = f.bounds.midY / full.extent.height
                    guard cx > m, cx < 1 - m, cy > m, cy < 1 - m else { continue }
                    // Face bounds are top-left origin, as the grid's rows are.
                    let box = CGRect(x: f.bounds.minX * k, y: f.bounds.minY * k, width: f.bounds.width * k, height: f.bounds.height * k)
                    if Self.skinIndices(in: box, grid: grid, width: width, height: height).count >= Self.minSkinPixels {
                        boxes.append(box)
                    }
                }
            }
            skin = grid
            faces = boxes
        }

        /// `image` rendered once and held as a bitmap (half floats, linear, as the working space).
        static func held(_ image: CIImage) -> CIImage {
            let e = image.extent.integral
            let w = Int(e.width), h = Int(e.height)
            var data = Data(count: w * h * 8)
            data.withUnsafeMutableBytes {
                EditRenderer.context.render(image, toBitmap: $0.baseAddress!, rowBytes: w * 8, bounds: e, format: .RGBAh,
                                            colorSpace: EditRenderer.linearSRGB)
            }
            return CIImage(bitmapData: data, bytesPerRow: w * 8, size: e.size, format: .RGBAh, colorSpace: EditRenderer.linearSRGB)
                .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
        }

        /// Grid indices of skin pixels in `box`.
        static func skinIndices(in box: CGRect, grid: [Float], width: Int, height: Int) -> [Int] {
            var out: [Int] = []
            for y in max(0, Int(box.minY))..<min(height, Int(box.maxY.rounded(.up))) {
                for x in max(0, Int(box.minX))..<min(width, Int(box.maxX.rounded(.up))) where grid[y * width + x] > 0.5 {
                    out.append(y * width + x)
                }
            }
            return out
        }

        /// Luma (0–100) per 8-bit channel value: Rec.709 weights on the encoded values.
        private static let lumaTables: [[Float]] = [0.2126, 0.7152, 0.0722].map { w in
            (0..<256).map { Float(100 * w * Double($0) / 255) }
        }

        /// The picture with `v` (and nothing else), measured.
        public func stats(_ v: Values) -> Stats {
            let s = v.applied(to: base)
            let light = EditRenderer.approximate(decoded, decodedWith: base, as: s, source: source)
            let picture = EditRenderer.finish(light, settings: s, analysis: analysis)
            var px = [UInt8](repeating: 0, count: width * height * 4)
            EditRenderer.context.render(picture, toBitmap: &px, rowBytes: width * 4, bounds: decoded.extent.integral,
                                        format: .RGBA8, colorSpace: SRGB.space)
            let (r, g, b) = (Self.lumaTables[0], Self.lumaTables[1], Self.lumaTables[2])
            var luma = [Float](repeating: 0, count: width * height)
            for i in 0..<luma.count { luma[i] = r[Int(px[i * 4])] + g[Int(px[i * 4 + 1])] + b[Int(px[i * 4 + 2])] }
            let blurred = EditAnalysis.boxMean(luma, width: width, height: height, radius: max(1, width / 200))
            let skins = faces.map { box in
                Double(percentile(Self.skinIndices(in: box, grid: skin, width: width, height: height).map { luma[$0] }, 0.95))
            }
            return Stats(brightEnd: Double(percentile(blurred, 0.99)), skin: skins)
        }

        /// The exposure (within the cap) where `f`, increasing with exposure, reaches `target`:
        /// regula falsi with the Illinois step (a handful of trials; bisection took eleven).
        private func exposure(reaching target: Double, _ f: (Double) -> Double) -> Double {
            let cap = AutoTuning.exposureCap
            var (a, fa) = (-cap, f(-cap) - target)
            if fa >= 0 { return a }
            var (b, fb) = (cap, f(cap) - target)
            if fb <= 0 { return b }
            var side = 0
            for _ in 0..<8 {
                let c = (a * fb - b * fa) / (fb - fa)
                let fc = f(c) - target
                if abs(fc) < 0.5 { return c }
                if fc < 0 {
                    (a, fa) = (c, fc)
                    if side < 0 { fb /= 2 }
                    side = -1
                } else {
                    (b, fb) = (c, fc)
                    if side > 0 { fa /= 2 }
                    side = 1
                }
            }
            return (a * fb - b * fa) / (fb - fa)
        }

        func solve(targets t: Targets, settings: EditSettings) -> Result {
            var v = Values()
            (v.temperature, v.tint) = (settings.temperature, settings.tint)
            (v.highlights, v.shadows, v.vibrance) = (t.highlights, t.shadows, AutoTuning.vibranceStart)
            func at(_ e: Double) -> Stats { var u = v; u.exposure = e; return stats(u) }
            let note: String
            if faces.isEmpty {
                let bright = exposure(reaching: t.brightEnd) { at($0).brightEnd }
                v.exposure = (t.exposureBias + bright) / 2
                note = String(format: "exposure %+.2f: halfway between %+.2f and the bright end at %.0f (%+.2f)",
                              v.exposure, t.exposureBias, t.brightEnd, bright)
            } else {
                v.exposure = exposure(reaching: t.skin) { at($0).brightestSkin ?? 0 }
                note = String(format: "exposure %+.2f: lightest face's skin to %.0f (%d faces)", v.exposure, t.skin, faces.count)
            }
            let limited = v.limited(asShotTemperature: source.asShotTemperature, asShotTint: source.asShotTint)
            return Result(values: limited, notes: [note], edit: settings)
        }
    }
}
