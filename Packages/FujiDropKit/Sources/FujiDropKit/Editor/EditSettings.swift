import CoreGraphics
import Foundation

/// One photo's edit: what the editor's sliders say, stored with the Photos edit (adjustment
/// data) so it can be reopened and changed. Every value's default is "no change".
///
/// Versioned: a later app that changes what a value means bumps `currentVersion`; older
/// versions decode with missing keys at their defaults and render as they did.
///
/// - 1: Highlights and Shadows bend the global tone curve.
/// - 2: Highlights and Shadows act locally (dark and bright regions each adjusted, local
///   contrast kept), with a little global curve; adds Smart Contrast and Dehaze.
/// - 3: noise reduction and burst stacks (an app that knew only version 2 would drop them
///   silently, so it doesn't open these).
public struct EditSettings: Codable, Equatable, Sendable {
    public static let currentVersion = 3

    /// Apple's noise reduction and sharpening for a RAF (`CIRAWFilter`), each 0…1.
    public struct Noise: Codable, Equatable, Sendable {
        public var luminance: Double
        public var color: Double
        public var sharpness: Double

        public init(luminance: Double, color: Double, sharpness: Double) {
            self.luminance = luminance
            self.color = color
            self.sharpness = sharpness
        }
    }

    /// A burst averaged into the picture (`StackPipeline`): the frames' camera keys
    /// (camera/name-size, which name the stack's cached DNG) and file names, in time order, and
    /// which of them is the edited photo (the others are aligned to it).
    public struct Stack: Codable, Equatable, Sendable {
        public var keys: [String]
        public var names: [String]
        public var reference: Int

        public init(keys: [String], names: [String], reference: Int) {
            self.keys = keys
            self.names = names
            self.reference = reference
        }

        /// Names the stack's cached files (`MergeCache` folder).
        public var cacheKey: String { MergeCache.key(for: keys + ["reference \(reference)"]) }
        /// File name of the stack's DNG and JPEG, without extension.
        public var fileName: String { "\(names.indices.contains(reference) ? names[reference] : "burst")-stack" }
    }

    /// Normalized crop rectangle in the straightened image, origin top-left, 0…1.
    public struct Crop: Codable, Equatable, Sendable {
        public var x: Double, y: Double, width: Double, height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        public static let full = Crop(x: 0, y: 0, width: 1, height: 1)

        /// Kept inside the image and at least 5 % on each side.
        public var clamped: Crop {
            let w = min(max(width, 0.05), 1), h = min(max(height, 0.05), 1)
            return Crop(x: min(max(x, 0), 1 - w), y: min(max(y, 0), 1 - h), width: w, height: h)
        }

        public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

        public var isFull: Bool { x <= 0.0001 && y <= 0.0001 && width >= 0.9999 && height >= 0.9999 }
    }

    public var version = EditSettings.currentVersion

    /// Stops measured when the edit was first opened, matching Apple's render to the camera's
    /// JPEG (Fuji's DR modes underexpose the RAW; Apple's default is also ~1 stop darker).
    /// Stored so the edit renders the same later without the camera's JPEG.
    public var baseExposure: Double = 0
    /// Stops on top of `baseExposure`: the Exposure slider.
    public var exposure: Double = 0
    /// White balance in kelvin and tint, as Core Image's RAW filter takes them. Nil = as shot.
    public var temperature: Double?
    public var tint: Double?

    /// Tone, −1…1 each.
    public var highlights: Double = 0
    public var shadows: Double = 0
    public var whites: Double = 0
    public var blacks: Double = 0

    /// Colour, −1…1 each.
    public var saturation: Double = 0
    public var vibrance: Double = 0

    /// 0…1: spreads apart tones crowded together in the histogram.
    public var smartContrast: Double = 0
    /// −1…1: removes haze (positive) or adds it.
    public var dehaze: Double = 0

    /// People tool (Vision's person mask): exposure in stops (−2…2) and contrast (−1…1).
    public var peopleExposure: Double = 0
    public var peopleContrast: Double = 0
    /// Skin (the person mask narrowed to skin colours), −1…1 each. Hue: − toward red, + toward
    /// yellow.
    public var skinWarmth: Double = 0
    public var skinSaturation: Double = 0
    public var skinHue: Double = 0

    public var usesPeople: Bool { usesPeopleTone || usesSkin }
    var usesPeopleTone: Bool { abs(peopleExposure) > 0.001 || abs(peopleContrast) > 0.001 }
    var usesSkin: Bool { abs(skinWarmth) > 0.001 || abs(skinSaturation) > 0.001 || abs(skinHue) > 0.001 }

    /// Version 2 and later: Highlights and Shadows act locally.
    public var usesLocalTone: Bool { version >= 2 }

    /// Degrees, −45…45; positive turns the picture counter-clockwise.
    public var straighten: Double = 0
    public var crop: Crop = .full

    /// Nil: Apple's defaults (edits from version 1; DNGs and stacks, which Core Image renders
    /// without noise reduction or sharpening).
    public var noise: Noise?
    /// Nil: the photo's own RAW, one frame.
    public var stack: Stack?

    public init() {}

    /// No edits, keeping this edit's base exposure match (Reset, and Before).
    public var cleared: EditSettings {
        var s = EditSettings()
        s.baseExposure = baseExposure
        return s
    }

    /// Whether the RAW decode (exposure, white balance, noise reduction, the stack's DNG) is
    /// the same: a decode or an analysis made for one can be reused for the other.
    public func sameDecode(as other: EditSettings) -> Bool {
        baseExposure + exposure == other.baseExposure + other.exposure
            && temperature == other.temperature && tint == other.tint
            && noise == other.noise && stack == other.stack
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case version, baseExposure, exposure, temperature, tint, highlights, shadows, whites, blacks
        case saturation, vibrance, straighten, crop, smartContrast, dehaze
        case peopleExposure, peopleContrast, skinWarmth, skinSaturation, skinHue
        case noise, stack
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        baseExposure = try c.decodeIfPresent(Double.self, forKey: .baseExposure) ?? 0
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
        tint = try c.decodeIfPresent(Double.self, forKey: .tint)
        highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? 0
        shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? 0
        whites = try c.decodeIfPresent(Double.self, forKey: .whites) ?? 0
        blacks = try c.decodeIfPresent(Double.self, forKey: .blacks) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
        vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? 0
        straighten = try c.decodeIfPresent(Double.self, forKey: .straighten) ?? 0
        crop = try c.decodeIfPresent(Crop.self, forKey: .crop) ?? .full
        smartContrast = try c.decodeIfPresent(Double.self, forKey: .smartContrast) ?? 0
        dehaze = try c.decodeIfPresent(Double.self, forKey: .dehaze) ?? 0
        peopleExposure = try c.decodeIfPresent(Double.self, forKey: .peopleExposure) ?? 0
        peopleContrast = try c.decodeIfPresent(Double.self, forKey: .peopleContrast) ?? 0
        skinWarmth = try c.decodeIfPresent(Double.self, forKey: .skinWarmth) ?? 0
        skinSaturation = try c.decodeIfPresent(Double.self, forKey: .skinSaturation) ?? 0
        skinHue = try c.decodeIfPresent(Double.self, forKey: .skinHue) ?? 0
        noise = try c.decodeIfPresent(Noise.self, forKey: .noise)
        stack = try c.decodeIfPresent(Stack.self, forKey: .stack)
    }

    /// JSON for the Photos adjustment data.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Nil when the data isn't ours or comes from a newer app version.
    public static func decode(_ data: Data) -> EditSettings? {
        guard let s = try? JSONDecoder().decode(EditSettings.self, from: data), s.version <= currentVersion else {
            return nil
        }
        return s
    }
}
