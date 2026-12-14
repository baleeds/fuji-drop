import CoreImage
import Foundation

/// SPIKE (Dec 13, 2026): edit RAFs from LibRaw's X-Trans demosaic instead of Core Image's.
///
/// Core Image paints fine, low-contrast detail on X-T1 files (fur, foliage) even with its noise
/// reduction and sharpening off; its moiré reduction (0.7 by default) and colour noise reduction
/// smear brightness detail further. LibRaw's Markesteijn 1-pass kept 1.5–1.9× the fine detail on
/// DSCF2826's fur, close to Capture One. 3-pass measured within 2 % for twice the time.
///
/// How: a RAF is converted once (`prepare`, ~2–3 s on a Mac) to a linear DNG in Caches, the way
/// "Save RAW as DNG" converts one (`XTransDecoder`, `ColorCleanup`), cropped to Core Image's own
/// frame so masks, crops and removals line up. While the switch is on and that DNG exists,
/// `EditRenderer.rawFilter` decodes it instead of the RAF: white balance, exposure and headroom
/// work as before. Core Image has no noise controls for a linear DNG, so the edit's Color Noise
/// and RAW Sharpening drive our own (`detail`): colour-only noise reduction, and sharpening of
/// brightness only. Luminance Noise Reduction does nothing yet.
public enum LibRawBacking {
    public static let enabledKey = "LibRawBacking.enabled"

    /// The switch (persisted).
    public static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// How backings are stored: lossless JPEG, about half the size of uncompressed.
    nonisolated(unsafe) static var compression = DNGWriter.Compression.losslessJPEG

    /// SPIKE: where the backing's colour matrices come from.
    public enum ProfileSource: String, Sendable {
        /// LibRaw's single (Adobe, D65) matrix.
        case libRaw = ""
        /// A DCP's two matrices (tungsten and daylight) and forward matrices.
        case dcpMatrices = "-m"
        /// Those and its hue/saturation tables.
        case dcpHueSat = "-mh"
    }
    /// The two matrices: on the X-T1 they follow Core Image's colour within 3 % at every white
    /// balance tried, where LibRaw's one matrix was 10 % redder 60 mired cooler.
    nonisolated(unsafe) public static var profileSource = ProfileSource.dcpMatrices
    /// Folder of DCPs named "<MAKE> <MODEL>.dcp" (RawTherapee's `dcpprofiles`).
    nonisolated(unsafe) public static var profileDirectory = URL(fileURLWithPath:
        "/Applications/RawTherapee.app/Contents/Resources/share/dcpprofiles", isDirectory: true)

    static func profile(make: String, model: String) -> DCPProfile? {
        let parts: DCPProfile.Part
        switch profileSource {
        case .libRaw: return nil
        case .dcpMatrices: return DCPProfile(model: model) ?? fromFile(.matrices)
        case .dcpHueSat: parts = .matricesAndHueSat
        }
        return fromFile(parts)
        func fromFile(_ parts: DCPProfile.Part) -> DCPProfile? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: profileDirectory.path)) ?? []
        let want = "\(make) \(model).dcp".lowercased()
        guard let name = names.first(where: { $0.lowercased() == want }) else { return nil }
        return try? DCPProfile(contentsOf: profileDirectory.appendingPathComponent(name), parts: parts)
        }
    }

    /// A RAW this can back: X-Trans RAFs.
    public static func canBack(_ raw: URL) -> Bool { raw.pathExtension.lowercased() == "raf" }

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LibRawBacking", isDirectory: true)
    }

    /// Where `raw`'s DNG is (or would be) cached: by name and size, as `RawCache` keys RAWs, so a
    /// RAF purged and downloaded again (a new modification date) finds its backing.
    static func cacheURL(for raw: URL) -> URL? {
        guard let size = try? raw.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return directory.appendingPathComponent("\(raw.deletingPathExtension().lastPathComponent)-\(size)\(formatSuffix)")
    }

    /// The format's part of a backing's name; a backing in any other is deleted (`removeOldFormats`).
    static var formatSuffix: String { "-v3\(profileSource.rawValue).dng" }

    /// The DNG to decode in place of `raw`: when the switch is on and it has been prepared. Marks
    /// it used (its modification date, at most hourly) for `trim`.
    public static func backing(for raw: URL) -> URL? {
        guard isEnabled, canBack(raw) else { return nil }
        if let temporary = exportLock.withLock({ exportBackings[raw.standardizedFileURL.path] }) { return temporary }
        guard let url = cacheURL(for: raw),
              let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return nil }
        if modified.timeIntervalSinceNow < -3600 {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return url
    }

    /// The most the backings may take together; past it the least recently used go (`trim`).
    /// 3 GB on a Mac, 1 GB on the phone.
    #if os(iOS)
    nonisolated(unsafe) public static var cacheLimit: Int64 = 1 << 30
    #else
    nonisolated(unsafe) public static var cacheLimit: Int64 = 3 << 30
    #endif

    /// Whether `raw` would be backed if prepared (switch on, a RAF) but isn't yet.
    public static func needsPreparing(_ raw: URL) -> Bool {
        isEnabled && canBack(raw) && backing(for: raw) == nil
    }

    /// Whether our noise reduction and sharpening (`detail`) stand in for Core Image's on `raw`:
    /// the switch on and a RAF, backed or not. Unbacked (the phone's editor, or the Mac's before
    /// its backing is ready), Core Image's own noise reduction, sharpening and moiré reduction
    /// are turned off on its decode, so the controls mean the same as on the backing.
    public static func ownsDetail(_ raw: URL) -> Bool { isEnabled && canBack(raw) }

    private static let exportLock = NSLock()
    nonisolated(unsafe) private static var exportBackings: [String: URL] = [:]

    /// Runs `body` (an export of `raw`) with `raw` backed: by its cached backing if there is one,
    /// else (the phone: none are kept) by one made now in the temporary folder and deleted after.
    /// Without the switch, or for a RAW it can't back, just runs `body`.
    public static func exporting<T>(_ raw: URL, _ body: () throws -> T) throws -> T {
        guard needsPreparing(raw) else { return try body() }
        let key = raw.standardizedFileURL.path
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LibRawExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            exportLock.withLock { exportBackings[key] = nil }
            try? FileManager.default.removeItem(at: folder)
        }
        let made = try write(raw, to: folder.appendingPathComponent("backing.dng"))
        lastExportReport = made
        exportLock.withLock { exportBackings[key] = folder.appendingPathComponent("backing.dng") }
        return try body()
    }
    /// The last export backing's line for the log (`write`'s report).
    nonisolated(unsafe) public static var lastExportReport: String?

    /// Converts `raw` to its cached DNG (blocking, heavy: hundreds of MB, ~2–3 s on a Mac).
    /// Returns the DNG and a line for the log.
    @discardableResult
    public static func prepare(_ raw: URL) throws -> (dng: URL, report: String) {
        guard let url = cacheURL(for: raw) else { throw EditRenderer.RenderError.cannotDecode(raw.lastPathComponent) }
        if FileManager.default.fileExists(atPath: url.path) { return (url, "cached") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        removeOldFormats()
        let report = try write(raw, to: url)
        trim(keeping: url)
        return (url, report)
    }

    /// Converts `raw` to a backing DNG at `url` (through a ".partial" beside it). Returns a line
    /// for the log.
    static func write(_ raw: URL, to url: URL) throws -> String {
        let start = Date()
        // Core Image's frame for this RAF (upright), which the edit's geometry is measured on.
        guard let apple = CIRAWFilter(imageURL: raw), let appleImage = apple.outputImage else {
            throw EditRenderer.RenderError.cannotDecode(raw.lastPathComponent)
        }
        let appleSize = (Int(appleImage.extent.width), Int(appleImage.extent.height))
        let baseline = Double(apple.baselineExposure)
        let layout = try XTransDecoder.layout(raw)

        var frame = try XTransDecoder.decode(raw)
        let decoded = Date()
        let native = ColorCleanup.clean(frame)
        frame.pixels = []
        let crop = appleFrame(layout: layout, appleSize: appleSize)
        let image = LinearImage(width: frame.width, height: frame.height, samples: .integer(native), crop: crop,
                                wb: frame.wb, camXYZ: frame.camXYZ, make: frame.make, model: frame.model,
                                properties: frame.properties)
        let partial = url.appendingPathExtension("partial")
        // The RAF's own BaselineExposure only: the editor adds the DR stops itself
        // (`Source.filmBaseExposure`), from the RAF.
        try DNGWriter.write(image, to: partial, baselineExposure: baseline, preview: nil, compression: compression,
                            profile: profile(make: frame.make, model: frame.model))
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: partial, to: url)
        return String(format: "LibRaw backing for %@: decode %.1f s, cleanup + write %.1f s, crop %d,%d %d×%d of %d×%d",
                            raw.lastPathComponent, decoded.timeIntervalSince(start), Date().timeIntervalSince(decoded),
                            crop.x, crop.y, crop.width, crop.height, frame.width, frame.height)
    }

    /// Deletes backings in an earlier format (v1: uncompressed), which are never read again.
    static func removeOldFormats() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where !name.hasSuffix(formatSuffix) && !name.hasSuffix(".partial") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Deletes the least recently used backings (by modification date) until the rest fit
    /// `cacheLimit`; never `keeping`.
    static func trim(in folder: URL = directory, keeping: URL? = nil, limit: Int64 = cacheLimit) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        var entries = files.filter { $0.pathExtension == "dng" }.compactMap { url -> (URL, Int64, Date)? in
            guard let v = try? url.resourceValues(forKeys: Set(keys)), let size = v.fileSize else { return nil }
            return (url, Int64(size), v.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = entries.reduce(0) { $0 + $1.1 }
        while total > limit, let oldest = entries.first {
            entries.removeFirst()
            if oldest.0.standardizedFileURL == keeping?.standardizedFileURL { continue }
            try? FileManager.default.removeItem(at: oldest.0)
            total -= oldest.1
        }
    }

    /// Core Image's frame within LibRaw's (both upright): the maker's recommended crop, keeping
    /// its right and bottom edges, widened or narrowed to Core Image's size (X-T1: LibRaw
    /// 4934×3296, inset 4896×3262 at 18,18; Core Image 4896×3264 at 18,16, measured to the pixel
    /// on landscape and portrait frames), then turned as LibRaw's `flip` turns the picture.
    static func appleFrame(layout: XTransDecoder.Layout, appleSize: (Int, Int)) -> (x: Int, y: Int, width: Int, height: Int) {
        let transposed = layout.flip & 4 != 0
        let sw = layout.width, sh = layout.height
        // Core Image's size in sensor orientation.
        let (aw, ah) = transposed ? (appleSize.1, appleSize.0) : (appleSize.0, appleSize.1)
        let inset = layout.inset ?? ((sw - aw) / 2, (sh - ah) / 2, aw, ah)
        func place(_ start: Int, _ length: Int, _ want: Int, _ total: Int) -> Int {
            min(max(start + length - want, 0), max(total - want, 0))
        }
        let x0 = place(inset.x, inset.width, aw, sw), y0 = place(inset.y, inset.height, ah, sh)
        // Sensor rect → upright rect (`XTransDecoder.applyFlip`'s mapping, inverted).
        var cols = x0..<(x0 + aw), rows = y0..<(y0 + ah)
        if layout.flip & 1 != 0 { cols = (sw - cols.upperBound)..<(sw - cols.lowerBound) }
        if layout.flip & 2 != 0 { rows = (sh - rows.upperBound)..<(sh - rows.lowerBound) }
        if transposed { swap(&cols, &rows) }
        return (cols.lowerBound, rows.lowerBound, cols.count, rows.count)
    }

    // MARK: Detail on the backed decode

    private static let lumaKeep = CIColorKernel(source: """
        kernel vec4 lumaKeep(__sample detail, __sample colour) {
          vec3 w = vec3(0.2126, 0.7152, 0.0722);
          return vec4(colour.rgb + (dot(detail.rgb, w) - dot(colour.rgb, w)), detail.a);
        }
        """)!

    // Guided filter (He et al.) on brightness, self-guided: smooths where the local variance is
    // about the noise's, keeps edges and texture where it's well above. Variance is taken about
    // the local mean (not E[x²] − E[x]²), so the half-float working format keeps its precision.
    private static let squaredDeviation = CIColorKernel(source: """
        kernel vec4 lnrDeviation(__sample image, __sample mean) {
          vec3 w = vec3(0.2126, 0.7152, 0.0722);
          float d = dot(image.rgb, w) - mean.r;
          return vec4(d * d, 0.0, 0.0, 1.0);
        }
        """)!
    private static let coefficients = CIColorKernel(source: """
        kernel vec4 lnrCoefficients(__sample mean, __sample variance, float eps) {
          float a = variance.r / (variance.r + eps);
          return vec4(a, mean.r * (1.0 - a), 0.0, 1.0);
        }
        """)!
    private static let applyCoefficients = CIColorKernel(source: """
        kernel vec4 lnrApply(__sample image, __sample ab) {
          vec3 w = vec3(0.2126, 0.7152, 0.0722);
          float l = dot(image.rgb, w);
          return vec4(image.rgb + (ab.r * l + ab.g - l), image.a);
        }
        """)!
    /// Capture sharpening on brightness: unsharp mask (`detail` against `blurred`), edges below
    /// `threshold` faded out, and with `halo` the result held toward the 3×3 neighbourhood's own
    /// range (`low`, `high`: brightness) so edges don't overshoot into bright and dark rims.
    private static let captureSharpen = CIColorKernel(source: """
        kernel vec4 capSharpen(__sample image, __sample blurred, __sample low, __sample high,
                               float amount, float threshold, float halo) {
          vec3 w = vec3(0.2126, 0.7152, 0.0722);
          float l = dot(image.rgb, w);
          float d = l - dot(blurred.rgb, w);
          float k = threshold > 0.0 ? smoothstep(0.5 * threshold, 1.5 * threshold, abs(d)) : 1.0;
          float s = l + amount * k * d;
          s = mix(s, clamp(s, low.r, high.r), halo);
          return vec4(image.rgb + (s - l), image.a);
        }
        """)!

    /// What the capture sharpener adds, as a picture: mid grey where it adds nothing, lighter
    /// or darker by 4 × what it adds to brightness (encoded).
    private static let sharpeningMap = CIColorKernel(source: """
        kernel vec4 capSharpenMap(__sample image, __sample blurred, __sample low, __sample high,
                                  float amount, float threshold, float halo) {
          vec3 w = vec3(0.2126, 0.7152, 0.0722);
          float l = dot(image.rgb, w);
          float d = l - dot(blurred.rgb, w);
          float k = threshold > 0.0 ? smoothstep(0.5 * threshold, 1.5 * threshold, abs(d)) : 1.0;
          float s = l + amount * k * d;
          s = mix(s, clamp(s, low.r, high.r), halo);
          float g = clamp(0.5 + 4.0 * (s - l), 0.0, 1.0);
          return vec4(g, g, g, image.a);
        }
        """)!

    /// SPIKE: `detail` returns `sharpeningMap` in place of the picture (the Mac's eye beside
    /// RAW Sharpening).
    nonisolated(unsafe) public static var showsSharpening = false

    /// Our noise reduction and sharpening on a backed decode at `scale` (of full size), driven by
    /// the edit's `noise` (each 0…1, Core Image's scale), on the sRGB-encoded picture:
    /// 1. **Noise Reduction**: the guided filter on brightness, 2 px at full size, smoothing
    ///    variation up to about 0.02 × the slider (encoded).
    /// 2. **Color Noise**: colour blurred with brightness kept (0.6 ≈ 3.5 px at full size).
    /// 3. **RAW Sharpening**: the capture sharpener, `sharpness` 0.85 ≈ Capture One's Amount 140,
    ///    with `radius`, `threshold` and `halo`.
    /// Below half size the noise and sharpening bands are gone in the resampling: steps 1 and 3,
    /// and the median in 2, are skipped.
    /// `gain` (stops) is exposure still to come after this step: the picture is brightened by it
    /// first (and back after), so the strengths match what the photo will look like.
    static func detail(_ image: CIImage, noise: EditSettings.Noise?, scale: Double, gain: Double = 0) -> CIImage {
        guard let noise else { return image }
        let e = image.extent
        guard !e.isInfinite, e.width >= 8, e.height >= 8 else { return image }
        func expose(_ i: CIImage, _ stops: Double) -> CIImage {
            stops == 0 ? i : i.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
        }
        var enc = expose(image, gain).applyingFilter("CILinearToSRGBToneCurve")
        let full = scale > 0.5
        if noise.luminance > 0.001, full {
            let radius = max(1, (2 * scale).rounded())
            // CIBoxBlur's "radius" is a box about that wide (1, 2: none; 3: 3×3; 5: 5×5; 10: 9×9).
            func box(_ i: CIImage) -> CIImage {
                i.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: 2 * radius + 1]).cropped(to: e)
            }
            let luma = enc.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
            let mean = box(luma)
            if let dev = squaredDeviation.apply(extent: e, arguments: [enc, mean]) {
                let sigma = 0.02 * noise.luminance
                if let ab = coefficients.apply(extent: e, arguments: [mean, box(dev), sigma * sigma]),
                   let out = applyCoefficients.apply(extent: e, arguments: [enc, box(ab)]) {
                    enc = out
                }
            }
        }
        if noise.color > 0.001 {
            let radius = 6 * noise.color * scale
            var colour = enc.clampedToExtent()
            if full { colour = colour.applyingFilter("CIMedianFilter") }
            if radius > 0.3 { colour = colour.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius]) }
            enc = lumaKeep.apply(extent: e, arguments: [enc, colour.cropped(to: e)]) ?? enc
        }
        if noise.sharpness > 0.001, full || showsSharpening {
            let blurred = enc.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(0.3, noise.radius * scale)]).cropped(to: e)
            let gray = enc.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)]).clampedToExtent()
            let low = gray.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 1]).cropped(to: e)
            let high = gray.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 1]).cropped(to: e)
            let args: [Any] = [enc, blurred, low, high, 1.6 * noise.sharpness, noise.threshold / 255, noise.halo]
            if showsSharpening, let map = sharpeningMap.apply(extent: e, arguments: args) {
                return expose(map.applyingFilter("CISRGBToneCurveToLinear"), -gain).cropped(to: e)
            }
            enc = captureSharpen.apply(extent: e, arguments: args) ?? enc
        } else if showsSharpening {
            let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: e)
            return expose(grey.applyingFilter("CISRGBToneCurveToLinear"), -gain)
        }
        return expose(enc.applyingFilter("CISRGBToneCurveToLinear"), -gain).cropped(to: e)
    }
}
