import CoreImage
import CryptoKit
import Foundation

/// Edits X-Trans RAFs from LibRaw's demosaic instead of Core Image's (docs/LIBRAW-PLAN.md).
///
/// Core Image paints fine, low-contrast detail on X-T1 files (fur, foliage) even with its noise
/// reduction and sharpening off; its moiré reduction (0.7 by default) and colour noise reduction
/// smear brightness detail further. LibRaw's Markesteijn 1-pass kept 1.5–1.9× the fine detail on
/// DSCF2826's fur, close to Capture One. 3-pass measured within 2 % for twice the time.
///
/// How: a RAF is converted once (`prepare`, ~2–3 s on a Mac) to a linear DNG in Caches, the way
/// "Save RAW as DNG" converts one (`XTransDecoder`, `ColorCleanup`), cropped to Core Image's own
/// frame so masks, crops and removals line up. Every X-Trans RAF decodes with LibRaw: once that
/// DNG exists, `EditRenderer.rawFilter` decodes it instead of the RAF; white balance, exposure
/// and headroom work as before. Core Image has no noise controls for a linear DNG, so the edit's
/// noise controls drive our own (`detail`). Other RAWs decode with Core Image, and so does a
/// RAF that isn't X-Trans (X-A, GFX), one LibRaw can't open, or one whose backing failed.
public enum LibRawBacking {
    /// Whether `raw` decodes with LibRaw: an X-Trans RAF (LibRaw asked once per file) whose
    /// backing hasn't failed this run.
    public static func uses(_ raw: URL) -> Bool {
        guard raw.pathExtension.lowercased() == "raf", !forcesApple, let file = File(raw) else { return false }
        if let known = probeLock.withLock({ probes[file.path].flatMap { $0.size == file.size ? $0 : nil } }),
           let usable = known.usable {
            return usable
        }
        let usable = XTransDecoder.isXTrans(raw)
        probeLock.withLock { probes[file.path, default: Probe(size: file.size)].usable = usable }
        return usable
    }

    /// Marks `raw`'s backing as failed: it decodes with Core Image for the rest of the run, so a
    /// RAF LibRaw rejects (or that runs the phone out of memory) isn't tried on every open.
    static func failed(_ raw: URL) {
        guard let file = File(raw) else { return }
        probeLock.withLock { probes[file.path, default: Probe(size: file.size)].usable = false }
    }

    /// A RAF's path and size: what its probe is remembered by.
    private struct File {
        var path: String, size: Int
        init?(_ raw: URL) {
            path = raw.standardizedFileURL.path
            guard let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue
            else { return nil }
            self.size = size
        }
    }

    /// What's known about a RAF, by path, for as long as its size stays the same.
    private struct Probe {
        var size: Int
        /// Whether it decodes with LibRaw (`uses`); nil until asked.
        var usable: Bool?
        /// `fingerprint`; nil until asked.
        var fingerprint: String?
    }
    private static let probeLock = NSLock()
    nonisolated(unsafe) private static var probes: [String: Probe] = [:]

    /// Probes only: Core Image's decode of every RAW, to compare with LibRaw's.
    nonisolated(unsafe) static var forcesApple = false

    /// How backings are stored: lossless JPEG, about half the size of uncompressed.
    nonisolated(unsafe) static var compression = DNGWriter.Compression.losslessJPEG

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LibRawBacking", isDirectory: true)
    }

    /// Where `raw`'s DNG is (or would be) cached: by name, size and a hash of the file's start
    /// (`fingerprint`), never its modification date, so a RAF purged and downloaded again finds
    /// its backing. Name and size alone aren't enough: uncompressed X-T1 and X-E2 RAFs are all the
    /// same size, and DSCF numbers repeat across bodies and when the counter rolls over.
    static func cacheURL(for raw: URL) -> URL? {
        guard let file = File(raw) else { return nil }
        var print = probeLock.withLock { probes[file.path].flatMap { $0.size == file.size ? $0.fingerprint : nil } }
        if print == nil {
            print = fingerprint(of: raw)
            probeLock.withLock { probes[file.path, default: Probe(size: file.size)].fingerprint = print }
        }
        guard let print else { return nil }
        return directory.appendingPathComponent("\(raw.deletingPathExtension().lastPathComponent)-\(file.size)-\(print)\(formatSuffix)")
    }

    /// 16 hex digits of SHA-256 over the file's first 64 KB: the RAF's header and its preview's
    /// EXIF (capture time, serial number) and first JPEG data, different for every frame.
    static func fingerprint(of raw: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: raw) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64 << 10), !head.isEmpty else { return nil }
        return SHA256.hash(data: head).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The format's part of a backing's name; a backing in any other is deleted (`removeOldFormats`).
    static let formatSuffix = "-v5.dng"

    /// The DNG to decode in place of `raw`, once it has been prepared. Marks it used (its
    /// modification date, at most hourly) for `trim`.
    public static func backing(for raw: URL) -> URL? {
        guard uses(raw), let url = cacheURL(for: raw),
              let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return nil }
        // An export's own reads don't count as use (`exporting`).
        if modified.timeIntervalSinceNow < -3600, !inExport(url) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return url
    }

    /// The most the backings may take together; past it the least recently used go (`trim`).
    /// 3 GB on a Mac, 1 GB on the phone.
    #if os(iOS)
    static let cacheLimit: Int64 = 1 << 30
    #else
    static let cacheLimit: Int64 = 3 << 30
    #endif

    /// Whether `raw` decodes from a backing that isn't made yet.
    public static func needsPreparing(_ raw: URL) -> Bool {
        uses(raw) && backing(for: raw) == nil
    }

    private static let exportLock = NSLock()
    /// Backings exports are reading, by path, with how many: `trim` leaves them alone.
    nonisolated(unsafe) private static var exportReads: [String: Int] = [:]

    private static func inExport(_ url: URL) -> Bool { exportLock.withLock { exportReads[url.path] != nil } }

    /// Runs `body` (an export of `raw`) with `raw` backed, its backing made now if there's none.
    /// One made for an export is cached as the least recently used, so it's the first `trim`
    /// drops: exporting a batch doesn't push the backings of photos being edited out of the cache,
    /// while the editor (or another export) can still use it like any other, at the same path.
    /// While `body` runs its backing is never trimmed. If the backing can't be made, `body` runs
    /// on Core Image's decode (`failed`).
    public static func exporting<T>(_ raw: URL, _ body: () throws -> T) throws -> T {
        guard uses(raw), let url = cacheURL(for: raw) else { return try body() }
        exportLock.withLock { exportReads[url.path, default: 0] += 1 }
        defer {
            exportLock.withLock {
                exportReads[url.path]! -= 1
                if exportReads[url.path] == 0 { exportReads[url.path] = nil }
            }
        }
        // Its own pool: the conversion's memory goes before the render starts.
        if backing(for: raw) == nil { autoreleasepool { _ = try? prepare(raw, forExport: true) } }
        return try body()
    }

    /// One lock per backing, so it's made once when the editor and exports ask together.
    private static let preparingLock = NSLock()
    nonisolated(unsafe) private static var preparing: [String: NSLock] = [:]

    /// Converts `raw` to its cached DNG (blocking, heavy: hundreds of MB, ~2–3 s on a Mac).
    /// Returns the DNG and a line for the log. If it can't, `raw` decodes with Core Image from
    /// then on (`failed`). `forExport`: made for an export, so the first to be trimmed.
    @discardableResult
    public static func prepare(_ raw: URL, forExport: Bool = false) throws -> (dng: URL, report: String) {
        guard let url = cacheURL(for: raw) else { throw EditRenderer.RenderError.cannotDecode(raw.lastPathComponent) }
        let lock = preparingLock.withLock {
            if let lock = preparing[url.path] { return lock }
            let lock = NSLock()
            preparing[url.path] = lock
            return lock
        }
        return try lock.withLock {
            if FileManager.default.fileExists(atPath: url.path) { return (url, "cached") }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            removeOldFormats()
            let report: String
            do { report = try write(raw, to: url) } catch {
                failed(raw)
                throw error
            }
            if forExport {
                try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: url.path)
            }
            trim(keeping: url)
            return (url, report)
        }
    }

    /// Converts `raw` to a backing DNG at `url` (through a ".partial" of its own beside it).
    /// Returns a line for the log.
    @discardableResult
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
        let partial = url.appendingPathExtension("\(UUID().uuidString).partial")
        // The RAF's own BaselineExposure only: the editor adds the DR stops itself
        // (`Source.filmBaseExposure`), from the RAF.
        try DNGWriter.write(image, to: partial, baselineExposure: baseline, preview: nil, compression: compression,
                            profile: DCPProfile(model: frame.model))
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: partial, to: url)
        return String(format: "LibRaw backing for %@: decode %.1f s, cleanup + write %.1f s, crop %d,%d %d×%d of %d×%d",
                            raw.lastPathComponent, decoded.timeIntervalSince(start), Date().timeIntervalSince(decoded),
                            crop.x, crop.y, crop.width, crop.height, frame.width, frame.height)
    }

    /// Deletes backings in an earlier format (v1: uncompressed; v3: RawTherapee's matrices; v4:
    /// named by name and size alone), which are never read again, and ".partial"s more than ten
    /// minutes old: left by a write that was interrupted (the app killed), and never finished.
    static func removeOldFormats(in folder: URL = directory) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let name = file.lastPathComponent
            if name.hasSuffix(".partial") {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                guard modified.timeIntervalSinceNow < -600 else { continue }
            } else if name.hasSuffix(formatSuffix) {
                continue
            }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Deletes the least recently used backings (by modification date) until the rest fit
    /// `cacheLimit`; never `keeping`, nor one an export is reading.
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
            if oldest.0.standardizedFileURL == keeping?.standardizedFileURL || inExport(oldest.0) { continue }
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
        // Sensor rect → upright rect (`XTransDecoder.decode`'s flip, as it copies bands).
        var cols = x0..<(x0 + aw), rows = y0..<(y0 + ah)
        if layout.flip & 1 != 0 { cols = (sw - cols.upperBound)..<(sw - cols.lowerBound) }
        if layout.flip & 2 != 0 { rows = (sh - rows.upperBound)..<(sh - rows.lowerBound) }
        if transposed { swap(&cols, &rows) }
        return (cols.lowerBound, rows.lowerBound, cols.count, rows.count)
    }

    // MARK: Detail on the backed decode

    /// Rec. 709 brightness, as the kernels below weigh it.
    private static func luma(_ i: CIImage) -> CIImage {
        let w = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        return i.applyingFilter("CIColorMatrix", parameters: ["inputRVector": w, "inputGVector": w, "inputBVector": w])
    }

    private static let kernels = MetalKernels.colorKernels(source, label: "LibRaw detail")

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    // `colour`'s colour with `detail`'s brightness.
    [[stitchable]] float4 lrLumaKeep(coreimage::sample_t detail, coreimage::sample_t colour) {
        return float4(colour.rgb + (luma(detail.rgb) - luma(colour.rgb)), detail.a);
    }
    // Guided filter (He et al.) on brightness, self-guided: smooths where the local variance is
    // about the noise's, keeps edges and texture where it's well above. Variance is taken about
    // the local mean (not E[x²] − E[x]²), so the half-float working format keeps its precision.
    [[stitchable]] float4 lrDeviation(coreimage::sample_t image, coreimage::sample_t mean) {
        float d = luma(image.rgb) - mean.r;
        return float4(d * d, 0.0, 0.0, 1.0);
    }
    [[stitchable]] float4 lrCoefficients(coreimage::sample_t mean, coreimage::sample_t variance, float eps) {
        float a = variance.r / (variance.r + eps);
        return float4(a, mean.r * (1.0 - a), 0.0, 1.0);
    }
    [[stitchable]] float4 lrApply(coreimage::sample_t image, coreimage::sample_t ab) {
        float l = luma(image.rgb);
        return float4(image.rgb + (ab.r * l + ab.g - l), image.a);
    }
    // Capture sharpening on brightness: unsharp mask (`image` against `blurred`), edges below
    // `threshold` faded out, and with `halo` the result held toward the 3×3 neighbourhood's own
    // range (`low`, `high`: brightness) so edges don't overshoot into bright and dark rims.
    [[stitchable]] float4 lrSharpen(coreimage::sample_t image, coreimage::sample_t blurred, coreimage::sample_t low,
                                    coreimage::sample_t high, float amount, float threshold, float halo) {
        float l = luma(image.rgb);
        float d = l - luma(blurred.rgb);
        float k = threshold > 0.0 ? smoothstep(0.5 * threshold, 1.5 * threshold, fabs(d)) : 1.0;
        float s = l + amount * k * d;
        s = mix(s, clamp(s, low.r, high.r), halo);
        return float4(image.rgb + (s - l), image.a);
    }
    """

    /// `name`'s kernel on `arguments` over `extent`; nil if it's missing.
    private static func run(_ name: String, _ extent: CGRect, _ arguments: [Any]) -> CIImage? {
        kernels[name]?.apply(extent: extent, arguments: arguments)
    }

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
    /// Decodes over this scale (of full size) get steps 1 and 3 of `detail`.
    static let fullDetailScale = 0.5

    static func detail(_ image: CIImage, noise: EditSettings.Noise?, scale: Double, gain: Double = 0) -> CIImage {
        guard let noise else { return image }
        let e = image.extent
        guard !e.isInfinite, e.width >= 8, e.height >= 8 else { return image }
        func expose(_ i: CIImage, _ stops: Double) -> CIImage {
            stops == 0 ? i : i.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
        }
        var enc = expose(image, gain).applyingFilter("CILinearToSRGBToneCurve")
        let full = scale > fullDetailScale
        if noise.luminance > 0.001, full {
            let radius = max(1, (2 * scale).rounded())
            // CIBoxBlur's "radius" is a box about that wide (1, 2: none; 3: 3×3; 5: 5×5; 10: 9×9).
            func box(_ i: CIImage) -> CIImage {
                i.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: 2 * radius + 1]).cropped(to: e)
            }
            let mean = box(luma(enc))
            if let dev = run("lrDeviation", e, [enc, mean]) {
                let sigma = 0.02 * noise.luminance
                if let ab = run("lrCoefficients", e, [mean, box(dev), sigma * sigma]),
                   let out = run("lrApply", e, [enc, box(ab)]) {
                    enc = out
                }
            }
        }
        if noise.color > 0.001 {
            let radius = 6 * noise.color * scale
            var colour = enc.clampedToExtent()
            if full { colour = colour.applyingFilter("CIMedianFilter") }
            if radius > 0.3 { colour = colour.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius]) }
            enc = run("lrLumaKeep", e, [enc, colour.cropped(to: e)]) ?? enc
        }
        if noise.sharpness > 0.001, full {
            let blurred = enc.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(0.3, noise.radius * scale)]).cropped(to: e)
            // The neighbourhood's range only matters with Halo Suppression on.
            var (low, high) = (enc, enc)
            if noise.halo > 0 {
                let gray = luma(enc).clampedToExtent()
                low = gray.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 1]).cropped(to: e)
                high = gray.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 1]).cropped(to: e)
            }
            let args: [Any] = [enc, blurred, low, high, 1.6 * noise.sharpness, noise.threshold / 255, noise.halo]
            enc = run("lrSharpen", e, args) ?? enc
        }
        return expose(enc.applyingFilter("CISRGBToneCurveToLinear"), -gain).cropped(to: e)
    }
}
