#if canImport(CoreML)
import CoreImage
import CoreML
import CoreVideo
import Foundation

/// Learned matting for a thing's mask (docs/MASKS-PLAN.md M4b2): the bundled MEMatte ViT-S
/// (real-world checkpoint; see tools/subject-matte), over the whole picture at half the long edge,
/// with a trimap from the thing's mask. It resolves hair and fine edges the colour fit leaves soft.
///
/// The model is a Core ML multifunction package with one fixed size per orientation (landscape
/// 2464×1632, portrait 1632×2464) sharing its weights; a picture is fitted inside (shrunk if
/// larger, never enlarged) and the rest padded as sure outside. It runs on the GPU: on an iPhone 16
/// the Neural Engine can't run it ("Unable to compute the prediction"), and on the Mac it's slower.
/// Loading and predictions are synchronous: call from a background queue.
public struct SubjectMatting: Sendable {
    enum MattingError: Error, LocalizedError {
        case modelMissing, badOutput

        var errorDescription: String? {
            switch self {
            case .modelMissing: return "matting model missing"
            case .badOutput: return "matting model output has the wrong shape"
            }
        }
    }

    struct Function: Equatable, Sendable {
        let name: String
        let width: Int
        let height: Int
    }

    static let functions = [
        Function(name: "landscape", width: 2464, height: 1632),
        Function(name: "portrait", width: 1632, height: 2464),
    ]

    /// The trimap's unsure band, a fraction of the picture's long edge: inside the mask's edge
    /// (`inside`) and outside it (`outside`); sure beyond, both ways (owner, Dec 7: 1.5 % out let
    /// neither a wooden floor in nor a hole in the hair). The most it is: a small or thin mask's
    /// is narrower (`fitted`).
    static let inside = 0.03, outside = 0.015
    /// A small or thin mask's band (`fitted`): halved, outside as inside, while it leaves less
    /// than `keptSure` of the mask sure inside (on DSCF3466 a sign 0.5 % of the picture had none
    /// left at the full band, and lost all but 0.02 % matted); never under `leastInside` of the
    /// long edge.
    static let keptSure = 0.25, leastInside = 0.004
    /// Where the mask counts as sure: over `sureInLevel` inside the band, under `sureOutLevel`
    /// outside it.
    static let sureInLevel = 0.95, sureOutLevel = 0.05

    public init() {}

    /// Matting is the largest thing the bake does (about +0.5 to 1.7 GB on an iPhone 16 while it
    /// runs), so the model is a heavy call (`ModelGate`: it waits for any other, with Core Image's
    /// caches emptied first), loaded for each matte and let go after it, never kept: the editor
    /// holds a lot already. Loading after the first time takes milliseconds (Core ML keeps the
    /// device's compiled model); the first after an install is what `warmUp` does at launch.
    private static let models = Dictionary(uniqueKeysWithValues: functions.map {
        ($0.name, GatedModel("SubjectMatte", computeUnits: .cpuAndGPU, function: $0.name, kept: false, weight: .heavy))
    })

    /// Compiles the model and loads each function once in the background, then lets them go, so
    /// the first photo after an install doesn't do it in the middle of its bake (with the editor's
    /// memory in use). Only once for each version of the model.
    public static func warmUp() {
        let key = "SubjectMatting.warmed", version = BundledModel.fingerprint("SubjectMatte")
        guard UserDefaults.standard.string(forKey: key) != version else { return }
        DispatchQueue.global(qos: .utility).async {
            for function in functions { models[function.name]!.warmUp() }
            UserDefaults.standard.set(version, forKey: key)
        }
    }

    /// The function for a picture: landscape unless it's taller than wide.
    static func function(for size: CGSize) -> Function { size.width >= size.height ? functions[0] : functions[1] }

    /// The thing's matte over `picture` (sRGB-encoded, as `EditRenderer.maskGuide` makes it), at
    /// the picture's extent, 8-bit: `mask` (0…1, at the picture's extent) as a trimap, the unsure
    /// band matted by the model, the sure parts as they are; the band fitted to the mask
    /// (`fitted`). A mask too small to keep anything sure inside is kept as it is, not matted.
    /// Shrunk to fit the model when the picture is larger than it, and enlarged back. The inputs
    /// are rendered, and Core Image's caches emptied, before the model loads; the model is let go
    /// before the result is made.
    public func matte(_ mask: CIImage, over picture: CIImage) throws -> CIImage { try mattePlane(mask, over: picture).image }

    /// `matte` as 8-bit pixels, at the picture's extent.
    func mattePlane(_ mask: CIImage, over picture: CIImage) throws -> MaskPlane {
        let e = picture.extent.integral
        let function = Self.function(for: e.size)
        let fit = min(1, Double(function.width) / e.width, Double(function.height) / e.height)
        let w = Int((e.width * fit).rounded()), h = Int((e.height * fit).rounded())
        // In the model's frame: the picture's top left at the canvas's top left (Core Image's y
        // runs up, the buffer's down).
        let toCanvas = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: Double(w) / e.width, y: Double(h) / e.height))
            .concatenating(CGAffineTransform(translationX: 0, y: Double(function.height - h)))
        let canvas = CGRect(x: 0, y: 0, width: function.width, height: function.height)
        let placed = CGRect(x: 0, y: function.height - h, width: w, height: h)
        let black = CIImage(color: .black).cropped(to: canvas)
        let inputs = try autoreleasepool { () -> (CVPixelBuffer, CVPixelBuffer)? in
            guard let (sureIn, sureOut) = Self.fitted(mask.clampedToExtent().transformed(by: toCanvas).cropped(to: placed),
                                                      longEdge: Double(max(w, h))) else { return nil }
            return (try buffer(picture.clampedToExtent().transformed(by: toCanvas).cropped(to: placed).composited(over: black),
                               canvas, kCVPixelFormatType_32BGRA),
                    try buffer(Self.trimap(sureIn: sureIn, sureOut: sureOut).composited(over: black),
                               canvas, kCVPixelFormatType_OneComponent8))
        }
        guard let (image, trimap) = inputs else {
            guard let kept = MaskPlane.eightBit(mask.cropped(to: e)) else { throw MattingError.badOutput }
            return kept
        }
        let alpha: CVPixelBuffer
        do {
            let output = try Self.models[function.name]!.predict { _ in
                try MLDictionaryFeatureProvider(dictionary: [
                    "image": MLFeatureValue(pixelBuffer: image), "trimap": MLFeatureValue(pixelBuffer: trimap),
                ])
            }
            guard let out = output.featureValue(for: "alpha")?.imageBufferValue,
                  CVPixelBufferGetWidth(out) == function.width, CVPixelBufferGetHeight(out) == function.height
            else { throw MattingError.badOutput }
            alpha = out
        } catch is GatedModel.LoadFailed { throw MattingError.modelMissing }
        // The matte where unsure, the sure parts as they are (1 inside, 0 outside), read from the
        // trimap as given (raw values, not colour-managed).
        func raw(_ buffer: CVPixelBuffer) -> CIImage {
            EditRenderer.grey(CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()]), weights: SIMD3(1, 0, 0)).cropped(to: placed)
        }
        let tri = raw(trimap)
        let sureIn = tri.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.75])
        let unsure = tri.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.25])
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: sureIn.applyingFilter("CIColorInvert")])
        let matte = raw(alpha)
            .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: sureIn, kCIInputMaskImageKey: unsure])
            .transformed(by: toCanvas.inverted())
            .cropped(to: e)
        guard let out = MaskPlane.eightBit(matte) else { throw MattingError.badOutput }
        return out
    }

    /// `sure` for `mask` (`longEdge` its long edge) with the band fitted to it: the full band,
    /// halved while it leaves less than `keptSure` of the mask sure inside, down to
    /// `leastInside`, so a small or thin mask keeps a sure middle. Nil when even the least leaves
    /// nothing sure inside: too small to matte.
    static func fitted(_ mask: CIImage, longEdge: Double) -> (inside: CIImage, outside: CIImage)? {
        let whole = EditRenderer.mean(mask.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.5]))
        guard whole > 0 else { return nil }
        var inside = Self.inside
        while true {
            let band = sure(mask, longEdge: longEdge, inside: inside, outside: inside * outside / Self.inside)
            let left = EditRenderer.mean(band.inside)
            if left >= keptSure * whole { return band }
            if inside <= leastInside { return left > 0 ? band : nil }
            inside = max(leastInside, inside / 2)
        }
    }

    /// Where the mask is sure inside, and sure outside (1, else 0): beyond the unsure band, `inside`
    /// of the long edge inside its edge (0.5) and `outside` outside it, and not soft (over
    /// `sureInLevel`, under `sureOutLevel`).
    static func sure(_ mask: CIImage, longEdge: Double, inside: Double = Self.inside,
                     outside: Double = Self.outside) -> (inside: CIImage, outside: CIImage) {
        func over(_ t: Double) -> CIImage { mask.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": t]) }
        func both(_ a: CIImage, _ b: CIImage) -> CIImage {
            a.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: b])
        }
        let inMask = over(0.5)
        return (both(EditRenderer.morphed(inMask, by: -inside * longEdge), over(sureInLevel)),
                both(EditRenderer.morphed(inMask.applyingFilter("CIColorInvert"), by: -outside * longEdge),
                     over(sureOutLevel).applyingFilter("CIColorInvert")))
    }

    /// The model's trimap: 0 sure out, 0.5 unsure, 1 sure in.
    static func trimap(sureIn: CIImage, sureOut: CIImage) -> CIImage {
        func halved(_ m: CIImage, bias: Double) -> CIImage {
            EditRenderer.channelMatrix(m, scale: SIMD3(repeating: 0.5), bias: SIMD3(repeating: bias))
        }
        // (0.5 + sureIn / 2) − sureOut / 2.
        return halved(sureOut, bias: 0).applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: halved(sureIn, bias: 0.5)])
            .cropped(to: sureIn.extent)
    }

    /// `image` rendered into a new pixel buffer of the canvas's size, raw values (no colour
    /// management: the picture is already sRGB-encoded).
    private func buffer(_ image: CIImage, _ canvas: CGRect, _ format: OSType) throws -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, Int(canvas.width), Int(canvas.height), format, attributes, &out) == kCVReturnSuccess,
              let out else { throw MattingError.badOutput }
        EditRenderer.context.render(image, to: out, bounds: canvas, colorSpace: nil)
        return out
    }
}
#endif
