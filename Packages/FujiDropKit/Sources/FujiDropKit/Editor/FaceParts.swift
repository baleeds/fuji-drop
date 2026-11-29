import CoreGraphics
import CoreImage
import CoreML
import Foundation
import Vision

/// Each face's parts (skin, eye whites, iris, lips, teeth, hair, brows), for the face tools.
///
/// Vision finds the faces (it finds the small ones in a group). Each face is cropped round its
/// box (`cropScale` × its size), turned upright by its roll, and given to two MediaPipe models
/// converted to Core ML (tools/face-models): Face Mesh V2's 478 landmarks, from the middle of
/// the crop, outline the face, eyes, iris, brows and lips; the hair segmenter, on the whole crop,
/// finds hair. Teeth and eye whites are the bright, colourless pixels inside the inner lips and
/// the eye outlines, judged against the face's own brightness so dark and bright photos read
/// alike. Each face's masks are laid back over the picture and flattened to one 8-bit mask per
/// part at the picture's size; hair is taken out of every face.
public struct FaceParts: @unchecked Sendable {
    public enum Part: String, CaseIterable, Sendable {
        case skin, eyeWhites, iris, lips, teeth, hair, brows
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
    /// Every face's outline (forehead to chin, ear to ear), the same way.
    public let outline: CIImage

    public func mask(_ part: Part) -> CIImage? { masks[part] }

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
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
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
        return FaceParts(faces: faces, masks: masks, outline: flatten(ovals, extent) ?? black)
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

        let hair = try models.hair(cropImage)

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

        var parts = [Part: [Float]]()
        for part in Part.allCases { parts[part] = [Float](repeating: 0, count: n * n) }
        var skin = parts[.skin]!, whites = skin, iris = skin, lips = skin, teeth = skin, hairPart = skin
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
                iris[i] = eyes[i] * inIris
                whites[i] = eyes[i] * (1 - inIris) * Float(ramp(Double(luma), 0.30, 0.50) * (1 - ramp(Double(chroma), 0.06, 0.12)))
                let redness = Double(cr - 0.5 * abs(cb))
                teeth[i] = inner[i] * Float(ramp(Double(luma), 0.40, 0.58) * (1 - ramp(Double(chroma), 0.08, 0.14)) * (1 - ramp(redness, 0.04, 0.09)))
                lips[i] = max(outer[i] - inner[i], 0)
                hairPart[i] = hair[i] * (1 - oval[i])
                skin[i] = oval[i] * (1 - eyes[i]) * (1 - brows[i]) * (1 - outer[i]) * (1 - hair[i])
            }
        }
        // Hair can reach the crop's edge: fade it out over the last 8 %, so it never ends in a line.
        let margin = S * 0.08
        for y in 0..<n {
            let fy = min(Double(y), Double(n - 1 - y)) / margin
            for x in 0..<n {
                let f = min(fy, min(Double(x), Double(n - 1 - x)) / margin)
                if f < 1 { hairPart[y * n + x] *= Float(max(f, 0)) }
            }
        }
        parts = [.skin: skin, .eyeWhites: whites, .iris: iris, .lips: lips, .teeth: teeth, .hair: hairPart, .brows: brows]

        // Back over the picture, each mask at about the crop's size in the picture.
        let fromCrop = toCrop.inverted()
        let m = max(64, min(n, Int(side.rounded())))
        func placed(_ v: [Float]) -> CIImage {
            let small = m < n ? resample(v, from: n, to: m) : v
            return EditRenderer.lumaImage(small, width: m, height: m)
                .transformed(by: CGAffineTransform(scaleX: S / Double(m), y: S / Double(m)).concatenating(fromCrop))
        }
        var masks = [Part: CIImage]()
        for (part, v) in parts where v.contains(where: { $0 > 0.05 }) { masks[part] = placed(v) }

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

    // MARK: Helpers

    /// A mask rendered to 8 bits at `extent`'s size; nil if it's empty.
    static func flatten(_ mask: CIImage, _ extent: CGRect) -> CIImage? {
        let w = Int(extent.width), h = Int(extent.height)
        var bytes = [UInt8](repeating: 0, count: w * h)
        EditRenderer.context.render(mask, toBitmap: &bytes, rowBytes: w, bounds: extent, format: .L8, colorSpace: nil)
        guard bytes.contains(where: { $0 > 12 }) else { return nil }
        return CIImage(bitmapData: Data(bytes), bytesPerRow: w, size: extent.size, format: .L8, colorSpace: nil)
    }

    /// Share of the picture a flattened mask covers.
    static func coverage(_ mask: CIImage) -> Double {
        let e = mask.extent, w = Int(e.width), h = Int(e.height)
        var bytes = [UInt8](repeating: 0, count: w * h)
        EditRenderer.context.render(mask, toBitmap: &bytes, rowBytes: w, bounds: e, format: .L8, colorSpace: nil)
        return Double(bytes.reduce(0) { $0 + Int($1) }) / 255 / Double(max(w * h, 1))
    }

    private static func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double { min(max((x - a) / (b - a), 0), 1) }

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
    private static func resample(_ v: [Float], from n: Int, to m: Int) -> [Float] {
        var out = [Float](repeating: 0, count: m * m)
        let k = Double(n) / Double(m)
        for y in 0..<m {
            let y0 = Int(Double(y) * k), y1 = max(y0 + 1, Int(Double(y + 1) * k))
            for x in 0..<m {
                let x0 = Int(Double(x) * k), x1 = max(x0 + 1, Int(Double(x + 1) * k))
                var sum: Float = 0
                for yy in y0..<min(y1, n) { for xx in x0..<min(x1, n) { sum += v[yy * n + xx] } }
                out[y * m + x] = sum / Float((min(y1, n) - y0) * (min(x1, n) - x0))
            }
        }
        return out
    }
}

/// The face models (tools/face-models), loaded once.
final class FaceModels: @unchecked Sendable {
    private let landmarkModel: MLModel
    private let hairModel: MLModel

    private init() throws {
        landmarkModel = try BundledModel.load("FaceLandmarks")
        hairModel = try BundledModel.load("HairSegmenter")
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
        let out = try landmarkModel.prediction(from: input(image, for: landmarkModel))
        guard let points = out.featureValue(for: "landmarks")?.multiArrayValue,
              let score = out.featureValue(for: "faceScore")?.multiArrayValue else { throw BundledModel.ModelError.missing("landmarks output") }
        let v = Self.floats(points)
        return ((0..<478).map { CGPoint(x: Double(v[$0 * 3]), y: Double(v[$0 * 3 + 1])) }, Self.floats(score).first ?? -1)
    }

    /// The 52 blendshape scores (`FaceMeshTopology.blendshapeNames`) from the 478 landmarks in
    /// the landmark model's 256-px crop. The model loads on first use.
    func blendshapes(_ points: [CGPoint]) throws -> [Float] {
        let model = try blendshapeModel()
        let inputs = FaceMeshTopology.blendshapeInputs
        let array = try MLMultiArray(shape: [1, NSNumber(value: inputs.count), 2], dataType: .float32)
        for (k, i) in inputs.enumerated() {
            array[[0, NSNumber(value: k), 0]] = NSNumber(value: Float(points[i].x))
            array[[0, NSNumber(value: k), 1]] = NSNumber(value: Float(points[i].y))
        }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["points": array]))
        guard let scores = out.featureValue(for: "blendshapes")?.multiArrayValue else { throw BundledModel.ModelError.missing("blendshapes output") }
        return Self.floats(scores)
    }

    private var blendshapes_: MLModel?
    private let blendshapeLock = NSLock()
    private func blendshapeModel() throws -> MLModel {
        blendshapeLock.lock()
        defer { blendshapeLock.unlock() }
        if let blendshapes_ { return blendshapes_ }
        let m = try BundledModel.load("FaceBlendshapes")
        blendshapes_ = m
        return m
    }

    /// Hair probability, 512×512, rows top-down.
    func hair(_ image: CGImage) throws -> [Float] {
        let out = try hairModel.prediction(from: input(image, for: hairModel))
        guard let hair = out.featureValue(for: "hair")?.multiArrayValue else { throw BundledModel.ModelError.missing("hair output") }
        return Self.floats(hair)
    }

    private func input(_ image: CGImage, for model: MLModel) throws -> MLFeatureProvider {
        guard let constraint = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint else {
            throw BundledModel.ModelError.missing("image input")
        }
        let value = try MLFeatureValue(cgImage: image, constraint: constraint, options: nil)
        return try MLDictionaryFeatureProvider(dictionary: ["image": value])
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
