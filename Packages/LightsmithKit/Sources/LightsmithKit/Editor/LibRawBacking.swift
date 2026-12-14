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
    private static let enabledKey = "LibRawBacking.enabled"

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

    /// Where `raw`'s DNG is (or would be) cached: by name, size and modification date.
    static func cacheURL(for raw: URL) -> URL? {
        guard let values = try? raw.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize else { return nil }
        let stamp = Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0)
        return directory.appendingPathComponent("\(raw.deletingPathExtension().lastPathComponent)-\(size)-\(stamp)-v2\(profileSource.rawValue).dng")
    }

    /// The DNG to decode in place of `raw`: when the switch is on and it has been prepared.
    public static func backing(for raw: URL) -> URL? {
        guard isEnabled, canBack(raw), let url = cacheURL(for: raw),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Whether `raw` would be backed if prepared (switch on, a RAF) but isn't yet.
    public static func needsPreparing(_ raw: URL) -> Bool {
        isEnabled && canBack(raw) && backing(for: raw) == nil
    }

    /// Converts `raw` to its cached DNG (blocking, heavy: hundreds of MB, ~2–3 s on a Mac).
    /// Returns the DNG and a line for the log.
    @discardableResult
    public static func prepare(_ raw: URL) throws -> (dng: URL, report: String) {
        guard let url = cacheURL(for: raw) else { throw EditRenderer.RenderError.cannotDecode(raw.lastPathComponent) }
        if FileManager.default.fileExists(atPath: url.path) { return (url, "cached") }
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
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        removeOldFormats()
        let partial = url.appendingPathExtension("partial")
        // The RAF's own BaselineExposure only: the editor adds the DR stops itself
        // (`Source.filmBaseExposure`), from the RAF.
        try DNGWriter.write(image, to: partial, baselineExposure: baseline, preview: nil, compression: compression,
                            profile: profile(make: frame.make, model: frame.model))
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: partial, to: url)
        let report = String(format: "LibRaw backing for %@: decode %.1f s, cleanup + write %.1f s, crop %d,%d %d×%d of %d×%d",
                            raw.lastPathComponent, decoded.timeIntervalSince(start), Date().timeIntervalSince(decoded),
                            crop.x, crop.y, crop.width, crop.height, frame.width, frame.height)
        return (url, report)
    }

    /// Deletes backings in an earlier format (v1: uncompressed), which are never read again.
    static func removeOldFormats() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where !name.hasSuffix("-v2\(profileSource.rawValue).dng") && !name.hasSuffix(".partial") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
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

    /// Our noise reduction and sharpening on a backed decode at `scale` (of full size), driven by
    /// the edit's `noise` (Core Image's 0…1 scale): colour blurred with brightness kept
    /// (`color` 0.6 ≈ 3.5 px at full size); brightness-only unsharp mask at 0.8 px
    /// (`sharpness` 0.85 ≈ Capture One's Amount 140). Works on the sRGB-encoded picture.
    static func detail(_ image: CIImage, noise: EditSettings.Noise?, scale: Double) -> CIImage {
        guard let noise, noise.color > 0.001 || noise.sharpness > 0.001 else { return image }
        let e = image.extent
        guard !e.isInfinite, e.width >= 8, e.height >= 8 else { return image }
        var enc = image.applyingFilter("CILinearToSRGBToneCurve")
        if noise.color > 0.001 {
            let radius = 6 * noise.color * scale
            var colour = enc.clampedToExtent()
            if scale > 0.5 { colour = colour.applyingFilter("CIMedianFilter") }
            if radius > 0.3 { colour = colour.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius]) }
            enc = lumaKeep.apply(extent: e, arguments: [enc, colour.cropped(to: e)]) ?? enc
        }
        // Below half size the 0.8 px band is gone in the resampling: no sharpening.
        if noise.sharpness > 0.001, scale > 0.5 {
            let sharp = enc.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 0.8 * scale, kCIInputIntensityKey: 1.6 * noise.sharpness,
            ]).cropped(to: e)
            enc = lumaKeep.apply(extent: e, arguments: [sharp, enc]) ?? enc
        }
        return enc.applyingFilter("CISRGBToneCurveToLinear").cropped(to: e)
    }
}
