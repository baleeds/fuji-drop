import CoreImage
import FujiDropKit
import ImageIO
#if canImport(UIKit)
import UIKit
#else
/// Lets `tools/rawprobe` run this file on a Mac against RAFs on disk.
struct UIImage {
    let cgImage: CGImage?
    init(cgImage: CGImage) { self.cgImage = cgImage }
    var size: CGSize { CGSize(width: cgImage?.width ?? 0, height: cgImage?.height ?? 0) }
    var scale: CGFloat { 1 }
}
#endif

/// Spike check 5: is Apple's RAW pipeline good enough to build an in-app editor on, for
/// X-T1 RAFs? Each step adds report lines and side-by-side images to judge by eye.
///
/// Steps run one at a time off the main thread (the model awaits each in turn), so the
/// mutable state needs no locking.
final class RAWProbe: @unchecked Sendable {
    struct Variant: Identifiable {
        let id = UUID()
        let label: String
        let image: UIImage
        var pixelSize: CGSize { CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale) }
    }

    struct Comparison: Identifiable {
        let id = UUID()
        let title: String
        let note: String
        let variants: [Variant]
        /// True for 100% crops, which should open at one image pixel per screen pixel.
        let actualPixels: Bool
    }

    struct Result: Identifiable {
        let id = UUID()
        let basename: String
        let headline: String
        let lines: [String]
        let comparisons: [Comparison]
    }

    enum ProbeError: LocalizedError {
        case cannotDecode, cannotRender(String)
        var errorDescription: String? {
            switch self {
            case .cannotDecode: return "CIRAWFilter could not open the RAF"
            case .cannotRender(let what): return "Could not render \(what)"
            }
        }
    }

    let raw: URL
    let basename: String
    private(set) var lines: [String] = []
    private(set) var comparisons: [Comparison] = []
    private var headlines: [String] = []

    private var nativeSize = CGSize(width: 4896, height: 3264)
    /// Full-resolution output size, upright: portrait shots swap width and height. Crop
    /// coordinates must use this, not `nativeSize` (the sensor's landscape size).
    private var outputSize = CGSize(width: 4896, height: 3264)
    private var drStops: Double?
    private var iso: Int?

    /// Shared, since creating a context per render is expensive. Default working space is
    /// extended linear sRGB at half float, so values above 1.0 survive until output.
    static let context = CIContext(options: [.cacheIntermediates: false])
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    init(raw: URL, basename: String) {
        self.raw = raw
        self.basename = basename
    }

    var result: Result {
        Result(basename: basename, headline: headlines.joined(separator: " · "), lines: lines, comparisons: comparisons)
    }

    func note(_ line: String) { lines.append(line) }

    // MARK: Steps

    /// Shooting settings, the Fuji MakerNote (DR mode), and what Apple's decoder reports.
    func metadata() throws {
        let bytes = (try? raw.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        note(String(format: "File: %@ (%.1f MB)", raw.lastPathComponent, Double(bytes) / 1e6))

        if let src = CGImageSourceCreateWithURL(raw as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
            let shutter = (exif[kCGImagePropertyExifExposureTime] as? Double).map { $0 >= 1 ? String(format: "%.1fs", $0) : "1/\(Int((1 / $0).rounded()))" } ?? "?"
            let aperture = (exif[kCGImagePropertyExifFNumber] as? Double).map { String(format: "f/%.1f", $0) } ?? "?"
            let bias = (exif[kCGImagePropertyExifExposureBiasValue] as? Double).map { String(format: "%+.1f EV", $0) } ?? "?"
            let focal = (exif[kCGImagePropertyExifFocalLength] as? Double).map { "\(Int($0)) mm" } ?? "?"
            let lens = exif[kCGImagePropertyExifLensModel] as? String ?? "unknown lens"
            note("Exposure: ISO \(iso.map(String.init) ?? "?"), \(shutter), \(aperture), comp \(bias), \(focal), \(lens)")

            if let fuji = props[kCGImagePropertyMakerFujiDictionary] as? [AnyHashable: Any] {
                let pairs = fuji.map { "\($0.key)=\($0.value)" }.sorted().prefix(25).joined(separator: ", ")
                note("ImageIO {MakerFuji}: \(fuji.count) keys: \(pairs)")
            } else {
                note("ImageIO {MakerFuji}: not exposed")
            }
        }

        if let jpeg = try? embeddedJPEG(), let maker = FujiMakerNote(jpeg: jpeg) {
            drStops = maker.dynamicRangeStops
            note("Fuji MakerNote (parsed from embedded JPEG): \(maker.summary)")
            if let dr = maker.effectiveDynamicRange { headlines.append("DR\(dr)") }
        } else {
            note("Fuji MakerNote: could not parse")
        }

        guard let f = CIRAWFilter(imageURL: raw) else { throw ProbeError.cannotDecode }
        nativeSize = f.nativeSize
        outputSize = f.outputImage?.extent.size ?? nativeSize
        let model = CIRAWFilter.supportedCameraModels.filter { $0.localizedCaseInsensitiveContains("X-T1") }
        note("Decoder: X-T1 in supportedCameraModels: \(model.isEmpty ? "no" : model.joined(separator: ", ")). Version \(f.decoderVersion.rawValue) (supported: \(f.supportedDecoderVersions.map(\.rawValue).joined(separator: ", ")))")
        note(String(format: "Decoder: native %d×%d, baselineExposure %.2f, as-shot WB %.0f K tint %.1f, gamut mapping %@",
                    Int(nativeSize.width), Int(nativeSize.height), f.baselineExposure,
                    f.neutralTemperature, f.neutralTint, f.isGamutMappingEnabled ? "on" : "off"))
        func amt(_ supported: Bool, _ value: Float) -> String { supported ? String(format: "%.2f", value) : "n/a" }
        note("Decoder defaults: lens correction \(f.isLensCorrectionSupported ? (f.isLensCorrectionEnabled ? "supported, on" : "supported, off") : "NOT supported"); "
             + "luma NR \(amt(f.isLuminanceNoiseReductionSupported, f.luminanceNoiseReductionAmount)), "
             + "color NR \(amt(f.isColorNoiseReductionSupported, f.colorNoiseReductionAmount)), "
             + "sharpness \(amt(f.isSharpnessSupported, f.sharpnessAmount)), "
             + "contrast \(amt(f.isContrastSupported, f.contrastAmount)), "
             + "detail \(amt(f.isDetailSupported, f.detailAmount)), "
             + "moiré \(amt(f.isMoireReductionSupported, f.moireReductionAmount)), "
             + "local tone map \(amt(f.isLocalToneMapSupported, f.localToneMapAmount)), "
             + String(format: "boost %.2f, shadow boost %.2f, EDR %.2f", f.boostAmount, f.boostShadowAmount, f.extendedDynamicRangeAmount))
        if let iso { headlines.append("ISO \(iso)") }
    }

    /// Apple's default look and brightness against the camera's own JPEG rendering. If Apple
    /// ignores the DR mode, DR200/DR400 shots come out about 1/2 EV darker than the camera's.
    ///
    /// Compares median luminance: the camera's DR modes also lift shadows hard, so a
    /// log-average (dominated by near-black pixels) overstates the gap by 1–2 EV.
    func lookAndBrightness() throws {
        let camera = try embeddedCGImage()
        let (apple, ms) = try time { try render(scaleToLongEdge: 1920) }
        let cameraLum = Self.luminancePercentiles(camera), appleLum = Self.luminancePercentiles(apple)
        let gaps = zip(cameraLum, appleLum).map { log2($0 / $1) }
        let ev = gaps[1]
        note(String(format: "Brightness: camera JPEG is %+.2f EV vs Apple default at the median (%+.2f at the 25th percentile, %+.2f at the 75th; positive = Apple darker). 1920 px RAW render took %d ms.",
                    ev, gaps[0], gaps[2], ms))

        var interpretation = "Compare across DR100 shots too: tone curves differ, so some offset is normal."
        if let stops = drStops, stops > 0 {
            if abs(ev - stops) < 0.5 {
                interpretation = String(format: "DR mode needs %.0f EV and the gap is %.2f EV: Apple looks like it IGNORES the DR mode.", stops, ev)
            } else if abs(ev) < 0.5 {
                interpretation = String(format: "DR mode needs %.0f EV but the gap is only %.2f EV: Apple looks like it compensates.", stops, ev)
            } else {
                interpretation = String(format: "DR mode needs %.0f EV, gap is %.2f EV: unclear, compare with DR100 shots.", stops, ev)
            }
        }
        note("Brightness: \(interpretation)")
        headlines.append(String(format: "%+.1f EV vs camera", ev))

        var variants = [Variant(label: "Camera JPEG", image: UIImage(cgImage: camera)),
                        Variant(label: "Apple default", image: UIImage(cgImage: apple))]
        if let stops = drStops, stops > 0 {
            let pushed = try render(scaleToLongEdge: 1920) { $0.exposure = Float(stops) }
            let left = log2(cameraLum[1] / Self.luminancePercentiles(pushed)[1])
            note(String(format: "Brightness: after %+.0f EV, the camera JPEG is still %+.2f EV brighter at the median.", stops, left))
            variants.append(Variant(label: String(format: "Apple %+.0f EV", stops), image: UIImage(cgImage: pushed)))
        }
        comparisons.append(Comparison(
            title: "Look: camera vs Apple",
            note: "The camera JPEG has the film simulation baked in. Check overall brightness, color and contrast, not sharpness (the camera preview is only 1920 px).",
            variants: variants, actualPixels: false))
    }

    /// How much highlight detail survives above white. Compares clipping at 0 EV and −2 EV,
    /// and measures values above 1.0 in a float render.
    func highlights() throws {
        let normal = try render(scaleToLongEdge: 1920)
        let minus2 = try render(scaleToLongEdge: 1920) { $0.exposure = -2 }
        let clip0 = Self.clippedFraction(normal), clip2 = Self.clippedFraction(minus2)
        note(String(format: "Highlights: %.2f%% of pixels clipped at 0 EV, %.2f%% at −2 EV (any channel ≥ 250/255). A big drop means there's detail to recover.", clip0 * 100, clip2 * 100))

        for edr: Float in [0, 1] {
            let stats = try floatStats { $0.extendedDynamicRangeAmount = edr }
            note(String(format: "Highlights (float, EDR %.0f): %.2f%% of pixels above 1.0, max %.2f (%.1f stops over white), 99.9th pct luminance %.2f",
                        edr, stats.overOne * 100, stats.max, stats.max > 1 ? log2(stats.max) : 0, stats.p999))
        }
        headlines.append(String(format: "clip %.1f%%→%.1f%%", clip0 * 100, clip2 * 100))
        comparisons.append(Comparison(
            title: "Highlights: 0 EV vs −2 EV",
            note: "Look at skies and bright areas. If they gain texture and color at −2 EV, highlight recovery has data to work with. Flat grey or magenta patches mean the sensor clipped.",
            variants: [Variant(label: "0 EV", image: UIImage(cgImage: normal)),
                       Variant(label: "−2 EV", image: UIImage(cgImage: minus2))],
            actualPixels: false))
    }

    /// Lens distortion and vignetting correction from the RAF's own data, if Apple supports it.
    func lensCorrection() throws {
        guard let f = CIRAWFilter(imageURL: raw) else { throw ProbeError.cannotDecode }
        guard f.isLensCorrectionSupported else {
            note("Lens correction: NOT supported for this file. Distortion/vignetting would need our own correction.")
            headlines.append("lens corr n/a")
            return
        }
        let on = try render(scaleToLongEdge: 1920) { $0.isLensCorrectionEnabled = true }
        let off = try render(scaleToLongEdge: 1920) { $0.isLensCorrectionEnabled = false }
        let diff = Self.meanAbsDifference(on, off)
        note(String(format: "Lens correction: supported, default %@. Mean difference on vs off: %.2f/255 (%d×%d vs %d×%d). Near 0 means it does nothing for this lens.",
                    f.isLensCorrectionEnabled ? "on" : "off", diff, on.width, on.height, off.width, off.height))
        headlines.append(String(format: "lens Δ%.1f", diff))
        comparisons.append(Comparison(
            title: "Lens correction on vs off",
            note: "Flip between them and watch straight lines near the edges (distortion) and the corners (vignetting).",
            variants: [Variant(label: "On", image: UIImage(cgImage: on)),
                       Variant(label: "Off", image: UIImage(cgImage: off))],
            actualPixels: false))
    }

    /// 100% crops: Apple's demosaic with its default noise reduction and sharpening, and with
    /// both turned off so X-Trans artifacts (smearing, "worms", false color) are visible.
    func detail() throws {
        let crop = 640
        let busiest = try busiestRegion(cropSize: crop)
        let centre = CGRect(x: (Int(outputSize.width) - crop) / 2, y: (Int(outputSize.height) - crop) / 2, width: crop, height: crop)

        guard let cooked = CIRAWFilter(imageURL: raw), let bare = CIRAWFilter(imageURL: raw) else { throw ProbeError.cannotDecode }
        if bare.isLuminanceNoiseReductionSupported { bare.luminanceNoiseReductionAmount = 0 }
        if bare.isColorNoiseReductionSupported { bare.colorNoiseReductionAmount = 0 }
        if bare.isSharpnessSupported { bare.sharpnessAmount = 0 }
        guard let cookedImage = cooked.outputImage, let bareImage = bare.outputImage else { throw ProbeError.cannotDecode }

        // The app's other decoder: LibRaw's Markesteijn demosaic plus the false-colour cleanup,
        // as DNG saves and merges use. Optional, so a LibRaw failure still leaves Apple's crops.
        var libRaw: (width: Int, height: Int, pixels: [UInt16], wb: [Float], camXYZ: [Float])?
        do {
            let (frame, ms) = try time { try XTransDecoder.decode(raw) }
            let (clean, cleanMs) = time { ColorCleanup.clean(frame) }
            libRaw = (frame.width, frame.height, clean, frame.wb, frame.camXYZ)
            note("Detail: LibRaw \(XTransDecoder.libRawVersion) decode \(ms) ms + colour cleanup \(cleanMs) ms, \(frame.width)×\(frame.height)")
        } catch {
            note("Detail: LibRaw decode failed: \(error.localizedDescription)")
        }

        for (title, rect) in [("busiest area", busiest), ("centre", centre)] {
            let (a, msA) = try time { try Self.crop(cookedImage, topLeftRect: rect) }
            let (b, msB) = try time { try Self.crop(bareImage, topLeftRect: rect) }
            note("Detail (\(title)): 100% crop at x \(Int(rect.minX)), y \(Int(rect.minY)); full-res crop render \(msA) ms default, \(msB) ms no-NR")
            var variants = [Variant(label: "Apple default", image: UIImage(cgImage: a)),
                            Variant(label: "No NR/sharpen", image: UIImage(cgImage: b))]
            // LibRaw keeps a few more border pixels than Apple (4934×3296 vs 4896×3264 on the
            // X-T1); assume Apple trims them evenly so both crops show the same area.
            let shifted = libRaw.map { rect.offsetBy(dx: Double($0.width - Int(outputSize.width)) / 2,
                                                     dy: Double($0.height - Int(outputSize.height)) / 2).integral }
            if let lib = libRaw, let shifted, let c = Self.libRawCrop(lib, topLeftRect: shifted, matching: a) {
                variants.append(Variant(label: "LibRaw", image: UIImage(cgImage: c)))
            }
            comparisons.append(Comparison(
                title: "Detail at 100%: \(title)",
                note: "Apple default, Apple with noise reduction and sharpening off, and LibRaw (Markesteijn, matched to Apple's brightness and colour). Look for smeared fine texture (foliage, hair), worm-like squiggles, and color speckles at edges.\(iso.map { " ISO \($0)." } ?? "")",
                variants: variants, actualPixels: true))
        }
    }

    /// Noise reduction tuned for the ISO (`NoiseTuning`, what the editor starts with) against
    /// Apple's default, at 100 % on the flattest mid-tone area and the busiest: the first shows
    /// noise, the second what the reduction costs in detail. Also measures the noise left in
    /// the flat crop (standard deviation of green minus its 3×3 mean, in 8-bit levels), to
    /// calibrate the table's rows on real files.
    func noise() throws {
        let crop = 480
        let flat = try busiestRegion(cropSize: crop, flattest: true)
        let busy = try busiestRegion(cropSize: crop)
        let isoValue = Double(iso ?? 0)
        let tuned = NoiseTuning.start(iso: isoValue > 0 ? isoValue : nil)
        var stronger = tuned
        stronger.luminance = min(1, tuned.luminance + 0.25)
        stronger.color = min(1, tuned.color + 0.15)
        let settings: [(String, EditSettings.Noise?)] = [
            ("Apple default", nil),
            (String(format: "Tuned %.2f/%.2f/%.2f", tuned.luminance, tuned.color, tuned.sharpness), tuned),
            (String(format: "Stronger %.2f/%.2f/%.2f", stronger.luminance, stronger.color, stronger.sharpness), stronger),
        ]
        var images: [CIImage] = []
        for (_, n) in settings {
            guard let f = CIRAWFilter(imageURL: raw) else { throw ProbeError.cannotDecode }
            if let n {
                if f.isLuminanceNoiseReductionSupported { f.luminanceNoiseReductionAmount = Float(n.luminance) }
                if f.isColorNoiseReductionSupported { f.colorNoiseReductionAmount = Float(n.color) }
                if f.isSharpnessSupported { f.sharpnessAmount = Float(n.sharpness) }
            }
            guard let image = f.outputImage else { throw ProbeError.cannotDecode }
            images.append(image)
        }
        for (title, rect) in [("flattest area", flat), ("busiest area", busy)] {
            var variants: [Variant] = []
            var measured: [String] = []
            for (i, image) in images.enumerated() {
                let cg = try Self.crop(image, topLeftRect: rect)
                variants.append(Variant(label: settings[i].0, image: UIImage(cgImage: cg)))
                measured.append(String(format: "%@ %.2f", settings[i].0, Self.highPassNoise(cg)))
            }
            note("Noise (\(title)): " + measured.joined(separator: ", "))
            comparisons.append(Comparison(
                title: "Noise at 100%: \(title)",
                note: "Apple's default, the editor's starting noise reduction for this ISO, and a stronger setting (luminance NR / colour NR / sharpening). Flat areas show noise; busy areas show what it costs in texture.\(iso.map { " ISO \($0)." } ?? "")",
                variants: variants, actualPixels: true))
        }
    }

    /// Standard deviation of green minus its 3×3 mean (8-bit levels): fine-grained noise plus
    /// the finest texture, so compare it between settings on the same crop.
    static func highPassNoise(_ cg: CGImage) -> Double {
        let (px, w, h) = rgba(cg, maxEdge: max(cg.width, cg.height))
        var sum = 0.0, sum2 = 0.0, n = 0.0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                var mean = 0.0
                for dy in -1...1 { for dx in -1...1 { mean += Double(px[((y + dy) * w + x + dx) * 4 + 1]) } }
                let d = Double(px[(y * w + x) * 4 + 1]) - mean / 9
                sum += d
                sum2 += d * d
                n += 1
            }
        }
        guard n > 1 else { return 0 }
        let m = sum / n
        return max(0, sum2 / n - m * m).squareRoot()
    }

    /// Renders `r` (top-left coordinates) from a LibRaw decode with `LinearRenderer`, its
    /// exposure and colour balance matched to `reference` (Apple's crop of the same area).
    private static func libRawCrop(_ lib: (width: Int, height: Int, pixels: [UInt16], wb: [Float], camXYZ: [Float]),
                                   topLeftRect r: CGRect, matching reference: CGImage) -> CGImage? {
        let x0 = Int(r.minX), y0 = Int(r.minY)
        let w = min(Int(r.width), lib.width - x0), h = min(Int(r.height), lib.height - y0)
        guard x0 >= 0, y0 >= 0, w > 0, h > 0 else { return nil }
        let gain = SIMD3(lib.wb[0], lib.wb[1], lib.wb[2]) / 65535
        let px = lib.pixels, stride = lib.width
        let load: (Int) -> SIMD3<Float> = { i in
            let j = ((y0 + i / w) * stride + x0 + i % w) * 3
            return SIMD3(Float(px[j]), Float(px[j + 1]), Float(px[j + 2])) * gain
        }
        let look = LinearRenderer.matchLook(width: w, height: h, camXYZ: lib.camXYZ, reference: reference, load: load)
        return LinearRenderer.render(width: w, height: h, camXYZ: lib.camXYZ, exposure: look.exposure,
                                     balance: look.balance, load: load)
    }

    /// How fast a screen-sized preview re-renders while sliders move: re-decoding the RAW for
    /// each change (exposure/WB), in draft mode, and adjusting an already-decoded image.
    func previewSpeed() throws {
        let longEdge = 1290.0  // roughly an iPhone screen width in pixels
        guard let f = CIRAWFilter(imageURL: raw) else { throw ProbeError.cannotDecode }
        f.scaleFactor = Float(longEdge / max(nativeSize.width, nativeSize.height))
        _ = try renderCG(f.outputImage, "warm-up")

        let exposures: [Float] = [-1, -0.5, 0, 0.5, 1, 0.75, 0.25, -0.25]
        func average(_ body: (Int) throws -> Void) rethrows -> Int {
            let start = Date()
            for i in exposures.indices { try body(i) }
            return Int(Date().timeIntervalSince(start) * 1000) / exposures.count
        }

        let rawMs = try average { i in
            f.exposure = exposures[i]
            f.neutralTemperature += i.isMultiple(of: 2) ? 100 : -100
            _ = try renderCG(f.outputImage, "preview")
        }
        f.isDraftModeEnabled = true
        let draftMs = try average { i in
            f.exposure = exposures[i]
            _ = try renderCG(f.outputImage, "draft preview")
        }
        f.isDraftModeEnabled = false
        f.exposure = 0
        guard let decoded = f.outputImage else { throw ProbeError.cannotDecode }
        let base = CIImage(cgImage: try renderCG(decoded, "base"))  // stands in for a cached decode
        let chainMs = try average { i in
            let adjusted = base
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposures[i]])
                .applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": 0.7, "inputShadowAmount": 0.4])
                .applyingFilter("CIVibrance", parameters: ["inputAmount": 0.3])
            _ = try renderCG(adjusted, "adjusted preview")
        }
        note("Preview speed (\(Int(longEdge)) px long edge, avg of \(exposures.count)): RAW re-decode per change \(rawMs) ms, draft mode \(draftMs) ms, exposure+highlight/shadow+vibrance on a cached decode \(chainMs) ms. Under ~33 ms feels live.")
        headlines.append("preview \(rawMs)/\(chainMs) ms")
    }

    // MARK: Rendering helpers

    private func embeddedJPEG() throws -> Data {
        let handle = try FileHandle(forReadingFrom: raw)
        defer { try? handle.close() }
        guard let header = RAFHeader(handle.readData(ofLength: RAFHeader.readLength)) else { throw ProbeError.cannotDecode }
        try handle.seek(toOffset: UInt64(header.jpegOffset))
        return handle.readData(ofLength: header.jpegLength)
    }

    private func embeddedCGImage() throws -> CGImage {
        let data = try embeddedJPEG()
        // Apply EXIF orientation so it lines up with CIRAWFilter's upright output.
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4096,
              ] as CFDictionary)
        else { throw ProbeError.cannotRender("embedded JPEG") }
        return cg
    }

    private func render(scaleToLongEdge longEdge: Double, configure: (CIRAWFilter) -> Void = { _ in }) throws -> CGImage {
        guard let f = CIRAWFilter(imageURL: raw) else { throw ProbeError.cannotDecode }
        f.scaleFactor = Float(min(1, longEdge / max(nativeSize.width, nativeSize.height)))
        configure(f)
        return try renderCG(f.outputImage, "preview")
    }

    private func renderCG(_ image: CIImage?, _ what: String) throws -> CGImage {
        guard let image, let cg = Self.context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: Self.sRGB)
        else { throw ProbeError.cannotRender(what) }
        return cg
    }

    /// Crops using top-left image coordinates (Core Image's origin is bottom-left).
    private static func crop(_ image: CIImage, topLeftRect r: CGRect) throws -> CGImage {
        let e = image.extent
        let rect = CGRect(x: e.minX + r.minX, y: e.maxY - r.maxY, width: r.width, height: r.height).intersection(e)
        guard let cg = context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: sRGB) else {
            throw ProbeError.cannotRender("crop")
        }
        return cg
    }

    private struct FloatStats { var overOne: Double; var max: Float; var p999: Float }

    private func floatStats(configure: (CIRAWFilter) -> Void) throws -> FloatStats {
        guard let f = CIRAWFilter(imageURL: raw) else { throw ProbeError.cannotDecode }
        f.scaleFactor = 0.25
        configure(f)
        guard let image = f.outputImage else { throw ProbeError.cannotDecode }
        let bounds = image.extent.integral
        let w = Int(bounds.width), h = Int(bounds.height)
        var buffer = [Float](repeating: 0, count: w * h * 4)
        buffer.withUnsafeMutableBytes { ptr in
            Self.context.render(image, toBitmap: ptr.baseAddress!, rowBytes: w * 16, bounds: bounds,
                                format: .RGBAf, colorSpace: Self.linearSRGB)
        }
        var over = 0
        var peak: Float = 0
        var lum = [Float]()
        lum.reserveCapacity(w * h)
        for p in stride(from: 0, to: buffer.count, by: 4) {
            let r = buffer[p], g = buffer[p + 1], b = buffer[p + 2]
            let m = max(r, g, b)
            if m > 1 { over += 1 }
            peak = max(peak, m)
            lum.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
        }
        lum.sort()
        let p999 = lum.isEmpty ? 0 : lum[min(lum.count - 1, Int(Double(lum.count) * 0.999))]
        return FloatStats(overOne: Double(over) / Double(max(w * h, 1)), max: peak, p999: p999)
    }

    /// Finds the crop with the most fine detail, measured on a small preview; with `flattest`,
    /// the one with the least among mid-tone areas (where noise shows most).
    private func busiestRegion(cropSize: Int, flattest: Bool = false) throws -> CGRect {
        let preview = try render(scaleToLongEdge: 612)
        let (px, w, h) = Self.rgba(preview, maxEdge: 612)
        let scale = outputSize.width / Double(w)
        let tile = max(4, Int(Double(cropSize) / scale))
        var best = (score: -1.0, x: 0, y: 0)
        for ty in stride(from: 0, through: h - tile - 1, by: max(1, tile / 2)) {
            for tx in stride(from: 0, through: w - tile - 1, by: max(1, tile / 2)) {
                var score = 0.0, level = 0.0
                for y in ty..<(ty + tile) {
                    for x in tx..<(tx + tile) {
                        let i = (y * w + x) * 4
                        let c = Int(px[i + 1]), right = Int(px[i + 5]), down = Int(px[i + w * 4 + 1])
                        score += Double(abs(c - right) + abs(c - down))
                        level += Double(c)
                    }
                }
                if flattest {
                    level /= Double(tile * tile)
                    guard level > 50, level < 200 else { continue }
                    score = 1e12 - score
                }
                if score > best.score { best = (score, tx, ty) }
            }
        }
        let x = min(max(0, Int(Double(best.x) * scale)), Int(outputSize.width) - cropSize)
        let y = min(max(0, Int(Double(best.y) * scale)), Int(outputSize.height) - cropSize)
        return CGRect(x: x, y: y, width: cropSize, height: cropSize)
    }

    private func time<T>(_ body: () throws -> T) rethrows -> (T, Int) {
        let start = Date()
        let value = try body()
        return (value, Int(Date().timeIntervalSince(start) * 1000))
    }

    // MARK: Pixel statistics

    /// RGBX8 sRGB pixels, downscaled so the long edge is at most `maxEdge`. Row 0 is the top.
    static func rgba(_ cg: CGImage, maxEdge: Int) -> ([UInt8], Int, Int) {
        let scale = min(1, Double(maxEdge) / Double(max(cg.width, cg.height)))
        let w = max(1, Int(Double(cg.width) * scale)), h = max(1, Int(Double(cg.height) * scale))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (px, w, h)
    }

    static let toLinear: [Double] = (0..<256).map { c in
        let v = Double(c) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    /// Linear luminance at the 25th, 50th and 75th percentiles (floored to stay above zero).
    static func luminancePercentiles(_ cg: CGImage) -> [Double] {
        let (px, w, h) = rgba(cg, maxEdge: 480)
        var lum = [Double]()
        lum.reserveCapacity(w * h)
        for p in stride(from: 0, to: w * h * 4, by: 4) {
            lum.append(0.2126 * toLinear[Int(px[p])] + 0.7152 * toLinear[Int(px[p + 1])] + 0.0722 * toLinear[Int(px[p + 2])])
        }
        lum.sort()
        return [0.25, 0.5, 0.75].map { max(1e-4, lum[min(lum.count - 1, Int(Double(lum.count) * $0))]) }
    }

    static func clippedFraction(_ cg: CGImage) -> Double {
        let (px, w, h) = rgba(cg, maxEdge: 960)
        var clipped = 0
        for p in stride(from: 0, to: w * h * 4, by: 4) where max(px[p], px[p + 1], px[p + 2]) >= 250 {
            clipped += 1
        }
        return Double(clipped) / Double(w * h)
    }

    static func meanAbsDifference(_ a: CGImage, _ b: CGImage) -> Double {
        let (pa, w, h) = rgba(a, maxEdge: 480)
        let (pb, w2, h2) = rgba(b, maxEdge: 480)
        guard w == w2, h == h2 else { return .nan }
        var sum = 0
        for p in stride(from: 0, to: w * h * 4, by: 4) {
            sum += abs(Int(pa[p]) - Int(pb[p])) + abs(Int(pa[p + 1]) - Int(pb[p + 1])) + abs(Int(pa[p + 2]) - Int(pb[p + 2]))
        }
        return Double(sum) / Double(w * h * 3)
    }
}
