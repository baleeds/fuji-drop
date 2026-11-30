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
/// - 3: scene masks (Sky, Greenery, Water) on one branch, noise reduction and burst stacks on
///   another; each app drops the other's fields, so neither should open the other's edits.
/// - 4: both together. Bumped so either version-3 app leaves these edits alone. (Some early
///   version-4 edits carry a `stack` key from editor burst stacking, since removed: ignored.)
/// - 5: a mask's Contrast, raised, is Smart Contrast on the region's own tones (was an S-curve
///   around its mid-tone, which lowering it still is).
/// - 6: on one branch Face Enhance (`faceSkin`, `faceEyes`, `faceMouth`; early edits have one
///   `faceEnhance` amount, read into all three); on another film looks (`look`, `lookAmount`, or
///   an imported `customLook`), grain (`grain`, `grainSize`), `halation` and `vignette`. Each
///   app drops the other's fields.
/// - 7: both together.
/// - 8: an imported look is stored in `look` too (an object, not a name). Bumped so version-7
///   apps, which read `look` as a name only, leave these edits alone; earlier edits render the
///   same and open as version 8. Bumped so either version-6 app leaves these edits alone; version-5 and
///   version-6 edits render the same and open as version 7.
///
/// Film edits (`stock` set, behind the film engine's developer setting) are saved as version 9,
/// so apps before the film engine leave them alone ("made in a newer Keepers") instead of
/// opening them as classic edits and dropping the stock; their own version is saved alongside
/// (`classicVersion`) and restored on opening. Classic edits stay version 8.
public struct EditSettings: Codable, Equatable, Sendable {
    public static let currentVersion = 8
    public static let filmVersion = 9

    /// Adjustments inside one mask region (`MaskRegion`). Exposure in stops (−2…2), the rest
    /// −1…1. Hue: − toward red, + toward yellow. A region uses only the fields it has
    /// (`MaskRegion.hasTone`, `hasColour`).
    public struct MaskAdjustments: Codable, Equatable, Sendable {
        public var exposure: Double = 0
        public var contrast: Double = 0
        public var warmth: Double = 0
        public var saturation: Double = 0
        public var hue: Double = 0

        public init(exposure: Double = 0, contrast: Double = 0, warmth: Double = 0, saturation: Double = 0, hue: Double = 0) {
            (self.exposure, self.contrast, self.warmth, self.saturation, self.hue) = (exposure, contrast, warmth, saturation, hue)
        }

        public var isIdentity: Bool { !usesTone && !usesColour }
        var usesTone: Bool { abs(exposure) > 0.001 || abs(contrast) > 0.001 }
        var usesColour: Bool { abs(warmth) > 0.001 || abs(saturation) > 0.001 || abs(hue) > 0.001 }

        private enum CodingKeys: String, CodingKey { case exposure, contrast, warmth, saturation, hue }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
            contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0
            warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? 0
            saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
            hue = try c.decodeIfPresent(Double.self, forKey: .hue) ?? 0
        }
    }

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
    /// Film edits only (`FilmLight`): how much of Shadows and Highlights acts by region rather
    /// than by each pixel's tone, 0…1; and Contrast, −1…1, steepening or flattening the stock's
    /// curve.
    public var shadowsLocal = FilmTuning.shadowsLocal
    public var highlightsLocal = FilmTuning.highlightsLocal
    public var contrast: Double = 0

    /// Colour, −1…1 each.
    public var saturation: Double = 0
    public var vibrance: Double = 0

    /// Film engine (`docs/FILM-PLAN.md`, behind the `filmEngine` developer setting until M6): the
    /// stock's id (`StockLibrary`), nil for the classic pipeline (Apple's render, then the tone
    /// curve). A film edit decodes linear and the stock does all the tone mapping. An id this
    /// app doesn't have renders as Standard.
    public var stock: String?
    /// Intensity: the stock mixed with Standard, 0…1.
    public var stockAmount: Double = 1
    public var usesFilm: Bool { stock != nil }

    /// Film look, nil for none, and how strongly it's applied, 0…1.
    public var look: Look?
    public var lookAmount: Double = 1
    /// Film grain (`FilmGrain`): amount and size, 0…1 each.
    public var grain: Double = 0
    public var grainSize: Double = EditSettings.defaultGrainSize
    public static let defaultGrainSize = 0.4
    /// Red glow around highlights (`FilmOptics.halation`), 0…1.
    public var halation: Double = 0
    /// Darker (negative) or lighter corners (`FilmOptics.vignette`), −1…1.
    public var vignette: Double = 0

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

    /// Face Enhance, 0…1 each, from the face parts (`FaceParts`): skin evened out; eyes (whites
    /// cleaner and brighter, irises livelier); teeth whiter and lips livelier.
    public var faceSkin: Double = 0
    public var faceEyes: Double = 0
    public var faceMouth: Double = 0
    public var usesFaces: Bool { faceSkin > 0.001 || faceEyes > 0.001 || faceMouth > 0.001 }
    /// Whether rendering needs the masks measured, and with face parts (Face Enhance, and Skin,
    /// which is exact on faces): the editor and the save ask the same.
    public var needsMasks: Bool { usesMasks || usesFaces }
    public var needsFaceParts: Bool { masksInUse.contains(.skin) || usesFaces }

    /// Scene masks (the scene model's sky, greenery and water), each minus the people.
    public var sky = MaskAdjustments()
    public var greenery = MaskAdjustments()
    public var water = MaskAdjustments()

    /// Every mask region's adjustments. People and skin read and write the People fields above
    /// (kept as they are for saved edits); people have tone only, skin colour only.
    public subscript(region: MaskRegion) -> MaskAdjustments {
        get {
            switch region {
            case .sky: return sky
            case .greenery: return greenery
            case .water: return water
            case .person: return MaskAdjustments(exposure: peopleExposure, contrast: peopleContrast)
            case .skin: return MaskAdjustments(warmth: skinWarmth, saturation: skinSaturation, hue: skinHue)
            }
        }
        set {
            switch region {
            case .sky: sky = newValue
            case .greenery: greenery = newValue
            case .water: water = newValue
            case .person: (peopleExposure, peopleContrast) = (newValue.exposure, newValue.contrast)
            case .skin: (skinWarmth, skinSaturation, skinHue) = (newValue.warmth, newValue.saturation, newValue.hue)
            }
        }
    }

    /// Regions with adjustments, in render order.
    public var masksInUse: [MaskRegion] { MaskRegion.allCases.filter { !self[$0].isIdentity } }
    public var usesMasks: Bool { !masksInUse.isEmpty }
    public var usesScene: Bool { masksInUse.contains { $0.sceneGroup != nil } }
    public var usesPeople: Bool { masksInUse.contains { $0.sceneGroup == nil } }

    /// Version 2 and later: Highlights and Shadows act locally.
    public var usesLocalTone: Bool { version >= 2 }
    /// Version 5 and later: a mask's Contrast, raised, spreads the region's own tones.
    public var usesSmartMaskContrast: Bool { version >= 5 }

    /// Degrees, −45…45; positive turns the picture counter-clockwise.
    public var straighten: Double = 0
    public var crop: Crop = .full

    /// Nil: Apple's defaults (edits from version 1; DNGs, which Core Image renders without
    /// noise reduction or sharpening).
    public var noise: Noise?

    public init() {}

    /// No edits, keeping this edit's base exposure match and pipeline (a film edit clears to
    /// Standard) (Reset, and Before).
    public var cleared: EditSettings {
        var s = EditSettings()
        s.baseExposure = baseExposure
        if usesFilm { s.stock = StockLibrary.standardID }
        return s
    }

    /// What Before (press and hold) shows: no edits (`cleared`); a film edit keeps its crop and
    /// straighten, so only the edit's look and light change.
    public var before: EditSettings {
        var s = cleared
        if usesFilm { (s.crop, s.straighten) = (crop, straighten) }
        return s
    }

    /// Decoded from an early version-4 edit made on a burst stack's DNG (editor stacking, since
    /// removed): its brightness, white balance and noise were set for that DNG, not the RAF.
    /// Never saved.
    public var madeOnStack = false

    /// Whether the RAW decode (pipeline, exposure, white balance, noise reduction) is
    /// the same: a decode or an analysis made for one can be reused for the other.
    public func sameDecode(as other: EditSettings) -> Bool {
        usesFilm == other.usesFilm
            && baseExposure + exposure == other.baseExposure + other.exposure
            && temperature == other.temperature && tint == other.tint
            && noise == other.noise
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case version, baseExposure, exposure, temperature, tint, highlights, shadows, whites, blacks
        case shadowsLocal, highlightsLocal, contrast
        case saturation, vibrance, look, lookAmount, grain, grainSize, halation, vignette, straighten, crop, smartContrast, dehaze
        case peopleExposure, peopleContrast, skinWarmth, skinSaturation, skinHue
        case sky, greenery, water
        case noise, faceSkin, faceEyes, faceMouth
        case stock, stockAmount
    }

    private enum RemovedKeys: String, CodingKey {
        case stack, faceEnhance, customLook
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
        shadowsLocal = try c.decodeIfPresent(Double.self, forKey: .shadowsLocal) ?? FilmTuning.shadowsLocal
        highlightsLocal = try c.decodeIfPresent(Double.self, forKey: .highlightsLocal) ?? FilmTuning.highlightsLocal
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
        vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? 0
        look = try c.decodeIfPresent(Look.self, forKey: .look)
        lookAmount = try c.decodeIfPresent(Double.self, forKey: .lookAmount) ?? 1
        grain = try c.decodeIfPresent(Double.self, forKey: .grain) ?? 0
        grainSize = try c.decodeIfPresent(Double.self, forKey: .grainSize) ?? Self.defaultGrainSize
        halation = try c.decodeIfPresent(Double.self, forKey: .halation) ?? 0
        vignette = try c.decodeIfPresent(Double.self, forKey: .vignette) ?? 0
        straighten = try c.decodeIfPresent(Double.self, forKey: .straighten) ?? 0
        crop = try c.decodeIfPresent(Crop.self, forKey: .crop) ?? .full
        smartContrast = try c.decodeIfPresent(Double.self, forKey: .smartContrast) ?? 0
        dehaze = try c.decodeIfPresent(Double.self, forKey: .dehaze) ?? 0
        peopleExposure = try c.decodeIfPresent(Double.self, forKey: .peopleExposure) ?? 0
        peopleContrast = try c.decodeIfPresent(Double.self, forKey: .peopleContrast) ?? 0
        skinWarmth = try c.decodeIfPresent(Double.self, forKey: .skinWarmth) ?? 0
        skinSaturation = try c.decodeIfPresent(Double.self, forKey: .skinSaturation) ?? 0
        skinHue = try c.decodeIfPresent(Double.self, forKey: .skinHue) ?? 0
        sky = try c.decodeIfPresent(MaskAdjustments.self, forKey: .sky) ?? MaskAdjustments()
        greenery = try c.decodeIfPresent(MaskAdjustments.self, forKey: .greenery) ?? MaskAdjustments()
        water = try c.decodeIfPresent(MaskAdjustments.self, forKey: .water) ?? MaskAdjustments()
        noise = try c.decodeIfPresent(Noise.self, forKey: .noise)
        faceSkin = try c.decodeIfPresent(Double.self, forKey: .faceSkin) ?? 0
        faceEyes = try c.decodeIfPresent(Double.self, forKey: .faceEyes) ?? 0
        faceMouth = try c.decodeIfPresent(Double.self, forKey: .faceMouth) ?? 0
        stock = try c.decodeIfPresent(String.self, forKey: .stock)
        stockAmount = try c.decodeIfPresent(Double.self, forKey: .stockAmount) ?? 1
        let removed = try decoder.container(keyedBy: RemovedKeys.self)
        if ![CodingKeys.faceSkin, .faceEyes, .faceMouth].contains(where: c.contains),
           let one = try removed.decodeIfPresent(Double.self, forKey: .faceEnhance) {
            (faceSkin, faceEyes, faceMouth) = (one, one, one)
        }
        madeOnStack = removed.contains(.stack)
        // Version-6 film edits kept an imported look under its own key.
        if let ref = try removed.decodeIfPresent(CustomLookRef.self, forKey: .customLook) { look = .imported(ref) }
    }

    /// JSON for the Photos adjustment data. A film edit is saved as `filmVersion`, its own version
    /// kept alongside (`classicVersion`) so switching it back to Classic later renders as before.
    public func encoded() throws -> Data {
        var s = self
        s.version = min(version, Self.currentVersion)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(s)
        guard usesFilm, var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        json["classicVersion"] = s.version
        json["version"] = Self.filmVersion
        return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    private struct FilmSaved: Decodable { let classicVersion: Int? }

    /// Nil when the data isn't ours or comes from a newer app version.
    public static func decode(_ data: Data) -> EditSettings? {
        guard var s = try? JSONDecoder().decode(EditSettings.self, from: data),
              s.version <= (s.usesFilm ? filmVersion : currentVersion) else {
            return nil
        }
        // Version 9 marks a saved film edit only (`encoded`); in memory it's the version it had.
        if s.version == filmVersion {
            s.version = min((try? JSONDecoder().decode(FilmSaved.self, from: data))?.classicVersion ?? currentVersion, currentVersion)
        }
        // Version 5 changed only raised mask contrast: a version-4 edit without any renders the
        // same as version 5, so it opens as one (and a later raise is the smart kind).
        if s.version == 4, !MaskRegion.allCases.contains(where: { s[$0].contrast > 0.001 }) { s.version = 5 }
        // Versions 6 to 8 only added fields or a way to store them: earlier edits render the same.
        if (5...7).contains(s.version) { s.version = 8 }
        return s
    }
}

/// A film look: built in, or an imported colour table. Stored in an edit's `look` key as the
/// built-in look's name, or the imported one's reference (`CustomLookRef`).
public enum Look: Codable, Equatable, Hashable, Sendable {
    case film(FilmLook)
    case imported(CustomLookRef)

    /// Its colour table; nil for an imported look this device doesn't have.
    public var table: ColorTable? {
        switch self {
        case .film(let look): return look.table
        case .imported(let ref): return CustomLooks.shared.lut(ref.id)?.table
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let ref = try? c.decode(CustomLookRef.self) {
            self = .imported(ref)
        } else {
            // A name this app doesn't know throws: the edit comes from a newer app.
            self = .film(try c.decode(FilmLook.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .film(let look): try c.encode(look)
        case .imported(let ref): try c.encode(ref)
        }
    }
}
