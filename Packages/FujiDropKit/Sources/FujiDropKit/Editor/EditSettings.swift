import CoreGraphics
import Foundation

/// One photo's edit: what the editor's sliders say, stored with the Photos edit (adjustment
/// data) so it can be reopened and changed. Every value's default is "no change".
///
/// Versioned: a later app that changes what a value means bumps `currentVersion`; older
/// versions decode with missing keys at their defaults. 2: noise reduction and burst stacks
/// (an app that knew only version 1 would drop them silently, so it doesn't open these).
public struct EditSettings: Codable, Equatable, Sendable {
    public static let currentVersion = 2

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

    /// Degrees, −45…45; positive turns the picture counter-clockwise.
    public var straighten: Double = 0
    public var crop: Crop = .full

    /// Nil: Apple's defaults (edits from version 1; DNGs and stacks, which Core Image renders
    /// without noise reduction or sharpening).
    public var noise: Noise?
    /// Nil: the photo's own RAW, one frame.
    public var stack: Stack?

    public init() {}

    /// True when nothing would change the picture (except the base exposure match).
    public var isIdentity: Bool {
        var plain = EditSettings()
        plain.baseExposure = baseExposure
        return self == plain
    }

    /// True when only the RAW decode would change (exposure, white balance, noise reduction,
    /// the stack): the rest of the
    /// pipeline can stay as it is.
    public func differsOnlyInDecode(from other: EditSettings) -> Bool {
        var a = self, b = other
        (a.exposure, a.temperature, a.tint, a.baseExposure, a.noise, a.stack) = (0, nil, nil, 0, nil, nil)
        (b.exposure, b.temperature, b.tint, b.baseExposure, b.noise, b.stack) = (0, nil, nil, 0, nil, nil)
        return a == b
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case version, baseExposure, exposure, temperature, tint, highlights, shadows, whites, blacks
        case saturation, vibrance, straighten, crop, noise, stack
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
