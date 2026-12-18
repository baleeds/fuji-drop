import CoreGraphics
import CoreImage
import CoreML
import Foundation
import Vision

/// Each face's parts (skin, eye whites, iris, lips, teeth, hair, brows, accessories), for the
/// face tools.
///
/// Vision finds the faces (it finds the small ones in a group). Each face is cropped round its
/// box (`cropScale` × its size), turned upright by its roll, and given to MediaPipe models
/// converted to Core ML (tools/face-models): Face Mesh V2's 478 landmarks, from the middle of
/// the crop, outline the face, eyes, iris, brows and lips; the hair segmenter, on the whole crop,
/// finds hair; the selfie multiclass segmenter, on the crop's middle, finds accessories (glasses,
/// hats, a mug or a microphone at the mouth), which are taken out of every part but hair. Teeth and eye whites are the bright, colourless pixels inside the inner lips and
/// the eye outlines, judged against the face's own brightness so dark and bright photos read
/// alike. Each face's masks are laid back over the picture and flattened to one 8-bit mask per
/// part at the picture's size; hair is taken out of every face.
public struct FaceParts: @unchecked Sendable {
    public enum Part: String, CaseIterable, Sendable {
        case skin, eyeWhites, iris, lips, teeth, hair, brows
        /// What's worn or held at the face. Clear glasses are only their frames (the eyes show
        /// through); sunglasses, the whole lens.
        case accessories
    }

    public struct Face: Sendable {
        /// The face outline's box in the picture, pixels, top-left origin.
        public let bounds: CGRect
        /// Face width in the picture, pixels.
        public var width: Double { bounds.width }
        /// Vision's roll, radians.
        public let roll: Double
        /// Eye outline height / width, mean of both eyes (closed ≈ 0.05, open ≈ 0.25–0.35).
        public let eyesOpen: Double
        /// Inner-lip area / face width² (closed ≈ 0, a broad smile ≈ 0.02).
        public let mouthOpen: Double
        /// The 478 landmarks in the picture, pixels, top-left origin.
        public let points: [CGPoint]
    }

    public let faces: [Face]
    /// One-channel 0…1 masks over the whole picture (Core Image coordinates, the picture's
    /// extent). Parts no face has are absent.
    public let masks: [Part: CIImage]

    public func mask(_ part: Part) -> CIImage? { masks[part] }

    /// What's measured once from these faces over the whole frame and kept as long as they are
    /// (`EyeShadows`' grids): every view of the photo then uses the same, where a zoomed view's
    /// decode holds only the area it shows (stretched past it).
    let kept = Kept()

    final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private var eyeShadows: [EyeShadows.Grid]?

        /// The grids kept, else `make()`'s, kept when made over the whole frame (`wholeFrame`).
        func eyeShadows(wholeFrame: Bool, _ make: () -> [EyeShadows.Grid]) -> [EyeShadows.Grid] {
            if let kept = lock.withLock({ eyeShadows }) { return kept }
            let made = make()
            if wholeFrame { lock.withLock { eyeShadows = made } }
            return made
        }

        private var blemishes: [Blemishes.Grid]?

        /// The blemishes found, kept as the eye shadows' grids are.
        func blemishes(wholeFrame: Bool, _ make: () -> [Blemishes.Grid]) -> [Blemishes.Grid] {
            if let kept = lock.withLock({ blemishes }) { return kept }
            let made = make()
            if wholeFrame { lock.withLock { blemishes = made } }
            return made
        }
    }

    /// The same faces with their skin widened to heads and necks (`PeopleMask.refiningSkin`: up to
    /// the hairline, chins, necks, ears), which Face Enhance smooths and the People mask shows.
    func with(skin: CIImage) -> FaceParts {
        var m = masks
        m[.skin] = skin
        return FaceParts(faces: faces, masks: m)
    }

    /// How much a hair probability counts as hair when taking it out of skin: only confident hair
    /// (the model's weak edge reaches onto bright foreheads under backlit hair).
    static func sureHair(_ p: Float) -> Float { ramp(p, 0.35, 0.65) }

    /// How much the accessories model's probability counts: none of the faint "others" it leaves
    /// on bare skin (median 0.02, rarely over 0.1, across 67 faces, Dec 4), all of it on what's
    /// really there (glasses, hats and the like read near 1).
    static func sureAccessory(_ p: Float) -> Float { ramp(p, 0.15, 0.5) }

    /// Show Mask colour for each part.
    public static func tint(_ part: Part) -> (red: Double, green: Double, blue: Double, alpha: Double) {
        switch part {
        case .skin: return (1, 0.6, 0.3, 0.35)
        case .eyeWhites: return (0, 1, 1, 0.9)
        case .iris: return (0.2, 0.4, 1, 0.9)
        case .lips: return (1, 0, 0.8, 0.75)
        case .teeth: return (1, 1, 0, 0.95)
        case .hair: return (0, 1, 0, 0.5)
        case .brows: return (1, 0, 0, 0.75)
        case .accessories: return (0.65, 0.15, 1, 0.6)
        }
    }

    /// Every part tinted, scaled over a picture of `extent` (the masks are measured at the fixed
    /// decode's size; any rendering of the same photo shares its aspect).
    public func overlay(over extent: CGRect) -> CIImage? {
        guard let first = masks.values.first else { return nil }
        let k = extent.width / first.extent.width
        let place = CGAffineTransform(scaleX: k, y: k).concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY))
        return Part.allCases.compactMap { part -> CIImage? in
            guard let mask = masks[part] else { return nil }
            let c = Self.tint(part)
            return EditRenderer.maskOverlay(mask.transformed(by: place), red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        }
        .reduce(CIImage?.none) { below, tint in below.map { tint.composited(over: $0) } ?? tint }?
        .cropped(to: extent)
    }

    /// The crop for hair and masks, in face box sides: wide enough for long hair, with the face
    /// above the middle (more room below, for hair to the shoulders).
    static let cropScale = 3.2
    static let faceHeightInCrop = 0.58
    /// Crops are measured at this size (the hair model's input).
    static let cropSize = 512
    /// The landmark model's crop, in face box sides, centred a little above the face box's centre
    /// (as MediaPipe frames it: the face filling ~2/3 of its input).
    static let landmarkScale = 1.44
    static let landmarkLift = 0.12
    /// Faces narrower than this (picture pixels) are skipped, and at most this many are measured.
    static let minFaceWidth = 20.0
    static let maxFaces = 24

    /// Measures an RGBA8 sRGB picture (`EditMasks`' fixed decode). Nil when it has no faces.
    static func measure(_ cg: CGImage) throws -> FaceParts? {
        let w = cg.width, h = cg.height
        let request = VNDetectFaceRectanglesRequest()
        try VisionGate.perform([request], on: VNImageRequestHandler(cgImage: cg, options: [:]))
        let found = (request.results ?? [])
            .filter { $0.boundingBox.width * Double(w) >= minFaceWidth }
            .sorted { $0.boundingBox.width > $1.boundingBox.width }
            .prefix(maxFaces)
        guard !found.isEmpty else { return nil }
        let models = try FaceModels.shared()
        let picture = CIImage(cgImage: cg)
        let extent = picture.extent
        let black = CIImage(color: .black).cropped(to: extent)
        func maximum(_ a: CIImage, _ b: CIImage) -> CIImage {
            a.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: b])
        }

        var layers = [Part: CIImage](), ovals = black, faces: [Face] = []
        for observation in found {
            guard let one = try measureFace(observation, picture: picture, models: models) else { continue }
            faces.append(one.face)
            for (part, mask) in one.masks { layers[part] = maximum(mask, layers[part] ?? black).cropped(to: extent) }
            ovals = maximum(one.oval, ovals).cropped(to: extent)
        }
        guard !faces.isEmpty else { return nil }
        // A face is never hair (a neighbour's crop sees it as "outside my face").
        if let hair = layers[.hair] {
            layers[.hair] = hair.applyingFilter("CIMultiplyCompositing", parameters: [
                kCIInputBackgroundImageKey: ovals.applyingFilter("CIColorInvert"),
            ]).cropped(to: extent)
        }
        // Flatten: one 8-bit mask per part at the picture's size, so rendering stays cheap.
        var masks = [Part: CIImage]()
        for (part, layer) in layers {
            guard let flat = flatten(layer, extent) else { continue }
            masks[part] = flat
        }
        return FaceParts(faces: faces, masks: masks)
    }

    // MARK: One face

    private struct Measured {
        let face: Face
        /// Each part, and the face outline, in the picture's coordinates.
        let masks: [Part: CIImage]
        let oval: CIImage
    }

    private static func measureFace(_ observation: VNFaceObservation, picture: CIImage, models: FaceModels) throws -> Measured? {
        let W = picture.extent.width, H = picture.extent.height
        let box = observation.boundingBox
        let faceSide = max(box.width * W, box.height * H), side = faceSide * cropScale
        let roll = observation.roll?.doubleValue ?? 0
        let S = Double(cropSize), n = cropSize
        // Picture → upright, face-centred coordinates (picture pixels).
        let upright = CGAffineTransform(translationX: -box.midX * W, y: -box.midY * H)
            .concatenating(CGAffineTransform(rotationAngle: -roll))
        let toCrop = upright
            .concatenating(CGAffineTransform(scaleX: S / side, y: S / side))
            .concatenating(CGAffineTransform(translationX: S / 2, y: S * faceHeightInCrop))
        let cropRect = CGRect(x: 0, y: 0, width: S, height: S)
        let source = picture.clampedToExtent()
        let crop = source.transformed(by: toCrop).cropped(to: cropRect)
        guard let cropImage = EditRenderer.context.createCGImage(crop, from: cropRect, format: .RGBA8, colorSpace: SRGB.space),
              let pixels = EditRenderer.rgba8Bytes(cropImage) else { return nil }

        guard let lm = try landmarks(observation, in: picture, models: models) else { return nil }
        // Into crop pixels, top-left origin.
        let P = lm.picture.map { p -> CGPoint in
            let q = CGPoint(x: p.x, y: H - p.y).applying(toCrop)
            return CGPoint(x: q.x, y: S - q.y)
        }

        // Hair over `above` extra rows on top of the crop (0 unless it reaches the crop's top).
        let (hair, above) = try Self.hair(cropImage, source: source, toCrop: toCrop, models: models)
        let accessories = try Self.accessories(in: cropImage, models: models)

        // Outlines.
        let T = FaceMeshTopology.self
        func pts(_ idx: [Int]) -> [CGPoint] { idx.map { P[$0] } }
        let ovalPts = pts(T.faceOval)
        let fw = Double((ovalPts.map(\.x).max() ?? 0) - (ovalPts.map(\.x).min() ?? 0))
        guard fw > 4 else { return nil }
        let soft = max(0.6, fw / 250)
        let oval = fill(ovalPts, n, soft: soft * 2)
        let outer = fill(pts(T.lipsOuter), n, soft: soft)
        let inner = fill(pts(T.lipsInner), n, soft: soft)
        let eyes = zip(fill(pts(T.leftEye), n, soft: soft), fill(pts(T.rightEye), n, soft: soft)).map { max($0, $1) }
        let brows = zip(fill(pts(T.leftBrowUpper) + pts(T.leftBrowLower).reversed(), n, soft: soft),
                        fill(pts(T.rightBrowUpper) + pts(T.rightBrowLower).reversed(), n, soft: soft)).map { max($0, $1) }
        let irises = [T.leftIris, T.rightIris].map { idx -> (CGPoint, Double) in
            let p = pts(idx)
            let c = CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
            return (c, p.map { Double(hypot($0.x - c.x, $0.y - c.y)) }.reduce(0, +) / Double(p.count))
        }

        // The face's own brightness: median luma inside the outline.
        var lumas: [Float] = []
        for i in stride(from: 0, to: n * n, by: 3) where oval[i] > 0.9 {
            let o = (i / n) * cropImage.bytesPerRow + (i % n) * 4
            lumas.append(Float(SRGB.luma(Double(pixels[o]) / 255, Double(pixels[o + 1]) / 255, Double(pixels[o + 2]) / 255)))
        }
        let reference = lumas.isEmpty ? 0.45 : max(Double(percentile(lumas, 0.5)), 0.02)
        let norm = Float(0.45 / reference)

        var skin = [Float](repeating: 0, count: n * n), whites = skin, iris = skin, lips = skin, teeth = skin, browPart = skin
        var hairPart = hair
        for y in 0..<n {
            for x in 0..<n {
                let i = y * n + x, o = y * cropImage.bytesPerRow + x * 4
                let r = Float(pixels[o]) / 255, g = Float(pixels[o + 1]) / 255, b = Float(pixels[o + 2]) / 255
                let luma = min((0.299 * r + 0.587 * g + 0.114 * b) * norm, 1)
                let cb = (-0.1687 * r - 0.3313 * g + 0.5 * b) * norm, cr = (0.5 * r - 0.4187 * g - 0.0813 * b) * norm
                let chroma = hypot(cb, cr)
                var inIris: Float = 0
                for (c, radius) in irises {
                    let d = Double(hypot(CGFloat(x) - c.x, CGFloat(y) - c.y))
                    inIris = max(inIris, Float(1 - ramp(d, radius * 0.85, radius * 1.0)))
                }
                // Whatever's worn or held over the face is none of its parts.
                let bare = 1 - accessories[i]
                iris[i] = bare * eyes[i] * inIris
                whites[i] = bare * eyes[i] * (1 - inIris) * Float(ramp(Double(luma), 0.30, 0.50) * (1 - ramp(Double(chroma), 0.06, 0.12)))
                let redness = Double(cr - 0.5 * abs(cb))
                teeth[i] = bare * inner[i] * Float(ramp(Double(luma), 0.40, 0.58) * (1 - ramp(Double(chroma), 0.08, 0.14)) * (1 - ramp(redness, 0.04, 0.09)))
                lips[i] = bare * max(outer[i] - inner[i], 0)
                browPart[i] = bare * brows[i]
                let h = i + above * n
                hairPart[h] *= 1 - oval[i]
                skin[i] = bare * oval[i] * (1 - eyes[i]) * (1 - brows[i]) * (1 - outer[i]) * (1 - sureHair(hair[h]))
            }
        }
        // Hair can reach the crop's edge: faded out over its last 8 %, so it never ends in a line.
        fadeEdges(&hairPart, width: n, height: n + above)
        let parts: [Part: [Float]] = [.skin: skin, .eyeWhites: whites, .iris: iris, .lips: lips, .teeth: teeth,
                                      .brows: browPart, .accessories: accessories]

        // Back over the picture, each mask at about the crop's size in the picture.
        let fromCrop = toCrop.inverted()
        let m = max(64, min(n, Int(side.rounded())))
        /// A grid `above` rows taller than the crop (hair) reaches that far over its top.
        func placed(_ v: [Float], above: Int = 0) -> CIImage {
            let rows = n + above, mh = Int((Double(rows) * Double(m) / S).rounded())
            let small = m < n ? resample(v, width: n, height: rows, to: m, mh) : v
            let (w, h) = m < n ? (m, mh) : (n, rows)
            return EditRenderer.lumaImage(small, width: w, height: h)
                .transformed(by: CGAffineTransform(scaleX: S / Double(w), y: S / Double(w)).concatenating(fromCrop))
        }
        var masks = [Part: CIImage]()
        for (part, v) in parts where v.contains(where: { $0 > 0.05 }) { masks[part] = placed(v) }
        if hairPart.contains(where: { $0 > 0.05 }) { masks[.hair] = placed(hairPart, above: above) }

        // Measurements, in the picture.
        func toPicture(_ p: CGPoint) -> CGPoint {
            let q = CGPoint(x: p.x, y: S - p.y).applying(fromCrop)
            return CGPoint(x: q.x, y: H - q.y)
        }
        let points = P.map(toPicture)
        let ovalInPicture = T.faceOval.map { points[$0] }
        let xs = ovalInPicture.map(\.x), ys = ovalInPicture.map(\.y)
        let bounds = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        func openness(_ idx: [Int]) -> Double {
            let p = pts(idx), xs = p.map(\.x), ys = p.map(\.y)
            return Double((ys.max()! - ys.min()!) / max(xs.max()! - xs.min()!, 1))
        }
        let face = Face(bounds: bounds, roll: roll,
                        eyesOpen: (openness(T.leftEye) + openness(T.rightEye)) / 2,
                        mouthOpen: Double(inner.reduce(0, +)) / (fw * fw),
                        points: points)
        return Measured(face: face, masks: masks, oval: placed(oval))
    }

    /// One face's landmarks: in the landmark model's upright 256-px crop (x right, y down; what
    /// the blendshape model takes) and in the picture (pixels, top-left origin).
    struct Landmarks {
        let crop: [CGPoint]
        let picture: [CGPoint]
    }

    /// Landmarks for a face Vision found: the face turned upright by its roll and framed as
    /// MediaPipe frames it. Nil if the model sees no face there.
    static func landmarks(_ observation: VNFaceObservation, in picture: CIImage, models: FaceModels) throws -> Landmarks? {
        let W = picture.extent.width, H = picture.extent.height
        let box = observation.boundingBox
        let faceSide = max(box.width * W, box.height * H)
        let roll = observation.roll?.doubleValue ?? 0
        let lmSide = 256.0, lmSpan = faceSide * landmarkScale
        let toLandmarks = CGAffineTransform(translationX: -box.midX * W, y: -box.midY * H)
            .concatenating(CGAffineTransform(rotationAngle: -roll))
            .concatenating(CGAffineTransform(translationX: 0, y: -faceSide * landmarkLift))
            .concatenating(CGAffineTransform(scaleX: lmSide / lmSpan, y: lmSide / lmSpan))
            .concatenating(CGAffineTransform(translationX: lmSide / 2, y: lmSide / 2))
        let rect = CGRect(x: 0, y: 0, width: lmSide, height: lmSide)
        guard let image = EditRenderer.context.createCGImage(picture.clampedToExtent().transformed(by: toLandmarks).cropped(to: rect),
                                                             from: rect, format: .RGBA8, colorSpace: SRGB.space)
        else { return nil }
        let lm = try models.landmarks(image)
        guard lm.score > faceScoreThreshold else { return nil }
        let back = toLandmarks.inverted()
        let inPicture = lm.points.map { p -> CGPoint in
            let q = CGPoint(x: p.x, y: lmSide - p.y).applying(back)
            return CGPoint(x: q.x, y: H - q.y)
        }
        return Landmarks(crop: lm.points, picture: inPicture)
    }

    /// How open a face's eyes are, 0…1: one minus the blendshape model's blink score, averaged
    /// over both eyes. Open eyes (squinting smiles too) measure ≈ 0.6–0.95; closed or looking
    /// down, below 0.5. Nil if the model sees no face.
    static func eyeOpenness(_ observation: VNFaceObservation, in picture: CIImage, models: FaceModels) throws -> Float? {
        guard let lm = try landmarks(observation, in: picture, models: models) else { return nil }
        let scores = try models.blendshapes(lm.crop)
        let names = FaceMeshTopology.blendshapeNames
        guard let left = names.firstIndex(of: "eyeBlinkLeft"), let right = names.firstIndex(of: "eyeBlinkRight"),
              scores.count == names.count else { return nil }
        return 1 - (scores[left] + scores[right]) / 2
    }

    /// Face-presence logit below which a crop is taken to have no face.
    static let faceScoreThreshold: Float = 0

    /// Accessories (0…1) over the `cropSize` crop (rows top-down), from the selfie multiclass
    /// segmenter on its middle `FaceModels.accessorySize` block: 1.6 face box sides at the
    /// crop's own scale, centred on the face (the crop puts it `faceHeightInCrop` up). Tighter
    /// than hair's crop so the face fills more of the model (at 3.2 sides thin wire frames were
    /// lost, Dec 4); faded out over the block's last 8 %, so its edge never shows as a line.
    static func accessories(in crop: CGImage, models: FaceModels) throws -> [Float] {
        let n = cropSize, a = FaceModels.accessorySize
        let x0 = (n - a) / 2, y0 = Int((Double(n) * (1 - faceHeightInCrop) - Double(a) / 2).rounded())
        var out = [Float](repeating: 0, count: n * n)
        guard let block = crop.cropping(to: CGRect(x: x0, y: y0, width: a, height: a)) else { return out }
        guard var map = try models.accessories(block) else { return out }
        map = map.map(sureAccessory)
        fadeEdges(&map, width: a, height: a)
        for r in 0..<a { out.replaceSubrange((y0 + r) * n + x0 ..< (y0 + r) * n + x0 + a, with: map[r * a ..< (r + 1) * a]) }
        return out
    }

    /// Fades a `width`×`height` mask to 0 on every edge, over 8 % of its width.
    static func fadeEdges(_ v: inout [Float], width: Int, height: Int) {
        let margin = Double(width) * 0.08
        for y in 0..<height {
            let fy = min(Double(y), Double(height - 1 - y)) / margin
            for x in 0..<width {
                let f = min(fy, min(Double(x), Double(width - 1 - x)) / margin)
                if f < 1 { v[y * width + x] *= Float(max(f, 0)) }
            }
        }
    }

    /// Hair reaching the crop's top (any of its top `hairTopBand` rows over 0.5: a big head of
    /// hair, a head bowed) carries on past it, where the crop's edge fade would cut it off
    /// (DSCF3575, a boy looking down: his crown was outside the crop). Then the hair model runs
    /// again on a crop `hairLift` of its side higher, and the two are joined into one grid that
    /// many rows taller: over their overlap the stronger of the two, each faded in from its own
    /// edge (8 % of the side, as the mask's edge fade) so neither edge shows.
    static let hairTopBand = 0.02
    static let hairLift = 1.0 / 3

    /// Hair (0…1) over the `cropSize` crop and `above` rows on top of it, rows top-down.
    /// `toCrop`: picture → the crop (Core Image coordinates); `source`: the picture, clamped.
    static func hair(_ crop: CGImage, source: CIImage, toCrop: CGAffineTransform,
                     models: FaceModels) throws -> (hair: [Float], above: Int) {
        let n = cropSize, S = Double(n)
        let hair = try models.hair(crop)
        guard hair[0..<(max(1, Int(S * hairTopBand)) * n)].contains(where: { $0 > 0.5 }) else { return (hair, 0) }
        let k = Int(S * hairLift)
        let rect = CGRect(x: 0, y: 0, width: S, height: S)
        let up = toCrop.concatenating(CGAffineTransform(translationX: 0, y: -Double(k)))
        guard let higher = EditRenderer.context.createCGImage(source.transformed(by: up).cropped(to: rect), from: rect,
                                                              format: .RGBA8, colorSpace: SRGB.space) else { return (hair, 0) }
        let top = try models.hair(higher)
        // Row t: the higher crop's row t, this crop's row t − k.
        let margin = S * 0.08
        var out = [Float](repeating: 0, count: n * (n + k))
        for t in 0..<(n + k) {
            let wa = t < k ? 1 : ramp(Float(n - 1 - t), 0, Float(margin)), wb = t >= n ? 1 : ramp(Float(t - k), 0, Float(margin))
            for x in 0..<n {
                let a = t < n ? top[t * n + x] : 0, b = t >= k ? hair[(t - k) * n + x] : 0
                out[t * n + x] = max(wa * a, wb * b)
            }
        }
        return (out, k)
    }

    // MARK: Helpers

    /// A mask rendered to 8 bits at `extent`'s size; nil if it's empty.
    static func flatten(_ mask: CIImage, _ extent: CGRect) -> CIImage? {
        let w = Int(extent.width), h = Int(extent.height)
        var bytes = [UInt8](repeating: 0, count: w * h)
        EditRenderer.context.render(mask, toBitmap: &bytes, rowBytes: w, bounds: extent, format: .L8, colorSpace: nil)
        guard bytes.contains(where: { $0 > 12 }) else { return nil }
        return CIImage(bitmapData: Data(bytes), bytesPerRow: w, size: extent.size, format: .L8, colorSpace: nil)
    }


    /// A polygon (crop pixels, top-left origin) filled into an n×n mask, rows top-down, softened.
    private static func fill(_ points: [CGPoint], _ n: Int, soft: Double) -> [Float] {
        var bytes = [UInt8](repeating: 0, count: n * n)
        guard points.count > 2,
              let c = CGContext(data: &bytes, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return [Float](repeating: 0, count: n * n) }
        c.setFillColor(gray: 1, alpha: 1)
        // The context's origin is bottom-left; its first row in memory is the top.
        c.move(to: CGPoint(x: points[0].x, y: CGFloat(n) - points[0].y))
        for p in points.dropFirst() { c.addLine(to: CGPoint(x: p.x, y: CGFloat(n) - p.y)) }
        c.closePath()
        c.fillPath()
        let mask = bytes.map { Float($0) / 255 }
        return soft > 0.5 ? EditAnalysis.blur(mask, width: n, height: n, sigma: soft) : mask
    }

    /// Box-averaged n×n → m×m (m < n).
    /// A `n`×`h` grid box-filtered down to `m`×`mh` (the same scale both ways).
    private static func resample(_ v: [Float], width n: Int, height h: Int, to m: Int, _ mh: Int) -> [Float] {
        var out = [Float](repeating: 0, count: m * mh)
        let k = Double(n) / Double(m)
        for y in 0..<mh {
            let y0 = min(Int(Double(y) * k), h - 1), y1 = max(y0 + 1, Int(Double(y + 1) * k))
            for x in 0..<m {
                let x0 = Int(Double(x) * k), x1 = max(x0 + 1, Int(Double(x + 1) * k))
                var sum: Float = 0
                for yy in y0..<min(y1, h) { for xx in x0..<min(x1, n) { sum += v[yy * n + xx] } }
                out[y * m + x] = sum / Float((min(y1, h) - y0) * (min(x1, n) - x0))
            }
        }
        return out
    }
}

/// The face models (tools/face-models), kept loaded (`GatedModel`): each loads on first use, is let
/// go on memory pressure, and loads again when next needed.
final class FaceModels: @unchecked Sendable {
    private let landmarkModel = GatedModel("FaceLandmarks")
    private let hairModel = GatedModel("HairSegmenter")
    private let blendshapeModel = GatedModel("FaceBlendshapes")
    private let accessoryModel = GatedModel("FaceAccessories")

    /// Fails if the landmark and hair models can't load.
    private init() throws {
        _ = try landmarkModel.loaded()
        _ = try hairModel.loaded()
    }

    static func shared() throws -> FaceModels {
        lock.lock()
        defer { lock.unlock() }
        if let instance { return instance }
        let m = try FaceModels()
        instance = m
        return m
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var instance: FaceModels?

    /// 478 points in the 256-px input (x right, y down) and the face-presence logit.
    func landmarks(_ image: CGImage) throws -> (points: [CGPoint], score: Float) {
        let out = try landmarkModel.predict { try BundledModel.input(image, for: $0) }
        guard let points = out.featureValue(for: "landmarks")?.multiArrayValue,
              let score = out.featureValue(for: "faceScore")?.multiArrayValue else { throw BundledModel.ModelError.missing("landmarks output") }
        let v = Self.floats(points)
        return ((0..<478).map { CGPoint(x: Double(v[$0 * 3]), y: Double(v[$0 * 3 + 1])) }, Self.floats(score).first ?? -1)
    }

    /// The 52 blendshape scores (`FaceMeshTopology.blendshapeNames`) from the 478 landmarks in
    /// the landmark model's 256-px crop. The model loads on first use.
    func blendshapes(_ points: [CGPoint]) throws -> [Float] {
        let inputs = FaceMeshTopology.blendshapeInputs
        let array = try MLMultiArray(shape: [1, NSNumber(value: inputs.count), 2], dataType: .float32)
        for (k, i) in inputs.enumerated() {
            array[[0, NSNumber(value: k), 0]] = NSNumber(value: Float(points[i].x))
            array[[0, NSNumber(value: k), 1]] = NSNumber(value: Float(points[i].y))
        }
        let out = try blendshapeModel.predict { _ in try MLDictionaryFeatureProvider(dictionary: ["points": array]) }
        guard let scores = out.featureValue(for: "blendshapes")?.multiArrayValue else { throw BundledModel.ModelError.missing("blendshapes output") }
        return Self.floats(scores)
    }

    /// Hair probability, 512×512, rows top-down.
    func hair(_ image: CGImage) throws -> [Float] {
        let out = try hairModel.predict { try BundledModel.input(image, for: $0) }
        guard let hair = out.featureValue(for: "hair")?.multiArrayValue else { throw BundledModel.ModelError.missing("hair output") }
        return Self.floats(hair)
    }

    /// The accessories model's input and output side: half the face crop (`FaceParts.cropSize`).
    static let accessorySize = 256

    /// Accessories probability (the selfie multiclass segmenter's "others"), 256×256, rows top-down;
    /// nil if the model can't load (then faces have no accessories, and every other part still
    /// measures). The model loads on first use.
    func accessories(_ image: CGImage) throws -> [Float]? {
        let out: MLFeatureProvider
        do { out = try accessoryModel.predict { try BundledModel.input(image, for: $0) } } catch is GatedModel.LoadFailed { return nil }
        guard let map = out.featureValue(for: "accessories")?.multiArrayValue else { throw BundledModel.ModelError.missing("accessories output") }
        return Self.floats(map)
    }

    /// A multi-array's values as Float, in logical order (shaped arrays follow its strides, which
    /// Core ML may pad).
    static func floats(_ a: MLMultiArray) -> [Float] {
        switch a.dataType {
        case .float16: return MLShapedArray<Float16>(a).scalars.map(Float.init)
        case .float32: return MLShapedArray<Float>(a).scalars
        case .double: return MLShapedArray<Double>(a).scalars.map(Float.init)
        default: return (0..<a.count).map { a[$0].floatValue }
        }
    }
}
