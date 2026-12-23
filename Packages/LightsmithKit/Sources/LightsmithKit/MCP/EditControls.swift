import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One whole-frame slider, as every place that shows or sets it reads it: both editors' panels
/// (`EditSlider(control, …)`), paste's summary, Auto's report, and Claude's tools and proposal.
/// A name (unique: Claude asks by it, paste and Auto write it), the panel's label where a heading
/// over it says the rest ("Amount" under Grain), its section (the group paste and presets use,
/// `EditSettings.Group`), range, where it starts, how its value reads, its track, what it does,
/// and how to read and set it on an edit.
/// Masks, ranges, curves and per-person values aren't here: they need more than a number.
public struct EditControl: Sendable {
    /// How a value reads: on the slider (`label`) and in a line of text (`text`).
    public enum Readout: Sendable, Equatable {
        /// ×100, whole: most sliders (−100…100, or 0…100).
        case hundredths
        /// The value itself, signed, to `decimals` places, then its unit: "+0.30 EV", "+1.5°".
        case value(decimals: Int, unit: String)
        /// 0…1 as a percentage: Intensity.
        case percent
        /// Grain's size in words.
        case grainSize
        /// Kelvin, to the nearest 50: White Balance's Temperature.
        case kelvin
    }

    public let name: String
    public let title: String
    public let section: EditSettings.Group
    public let range: ClosedRange<Double>
    public let readout: Readout
    public let track: SliderTrack
    public let help: String
    public let get: @Sendable (EditSettings) -> Double
    /// Sets it on an edit, as the panel's slider does (the value already in range).
    public let set: @Sendable (inout EditSettings, Double) -> Void
    /// Where the slider's tick is and a double-click puts it, on `settings`.
    public let defaultValue: @Sendable (EditSettings) -> Double

    public init(_ name: String, title: String? = nil, _ section: EditSettings.Group, range: ClosedRange<Double> = SliderRange.standard,
                readout: Readout = .hundredths, track: SliderTrack = .plain, _ help: String,
                defaultValue: @escaping @Sendable (EditSettings) -> Double = { _ in 0 },
                get: @escaping @Sendable (EditSettings) -> Double, set: @escaping @Sendable (inout EditSettings, Double) -> Void) {
        self.name = name
        self.title = title ?? name
        self.section = section
        self.range = range
        self.readout = readout
        self.track = track
        self.help = help
        self.defaultValue = defaultValue
        self.get = get
        self.set = set
    }

    /// One field of the edit.
    public init(_ name: String, title: String? = nil, _ section: EditSettings.Group, range: ClosedRange<Double> = SliderRange.standard,
                readout: Readout = .hundredths, track: SliderTrack = .plain, _ help: String, defaultValue: Double = 0,
                field: WritableKeyPath<EditSettings, Double>) {
        nonisolated(unsafe) let field = field
        self.init(name, title: title, section, range: range, readout: readout, track: track, help, defaultValue: { _ in defaultValue },
                  get: { $0[keyPath: field] }, set: { $0[keyPath: field] = $1 })
    }

    /// The unit Claude is told ("EV", "°"), when the value isn't a plain number.
    public var unit: String? {
        switch readout {
        case .value(_, let unit): unit
        case .kelvin: "K"
        default: nil
        }
    }

    /// `v` as the slider's readout shows it: "25", "+0.30 EV", "80%", "Fine".
    public func label(_ v: Double) -> String {
        switch readout {
        case .hundredths: String(Int(Self.whole(v * 100)))
        case .value(let decimals, let unit): String(format: "%+.\(decimals)f", Self.rounded(v, decimals)) + (unit == "°" ? unit : " " + unit)
        case .percent: "\(Int(Self.whole(v * 100)))%"
        case .grainSize: v < 0.34 ? "Fine" : v < 0.67 ? "Medium" : "Coarse"
        case .kelvin: EditRenderer.Source.kelvinLabel(v)
        }
    }

    /// `v` in a line of text (paste's summary, Auto's report, Claude's proposal): as the slider
    /// shows it, with its sign where the slider goes both ways or `signed` asks (an offset).
    public func text(_ v: Double, signed: Bool = false) -> String {
        let sign = signed || range.lowerBound < 0 ? "+" : ""
        switch readout {
        case .value, .kelvin: return label(v)
        case .hundredths: return String(format: "%\(sign).0f", Self.whole(v * 100))
        case .percent: return String(format: "%\(sign).0f%%", Self.whole(v * 100))
        case .grainSize: return signed ? String(format: "%+.0f", Self.whole(v * 100)) : label(v)
        }
    }

    /// Rounded, and never −0.
    private static func whole(_ x: Double) -> Double { x.rounded() + 0 }
    private static func rounded(_ x: Double, _ decimals: Int) -> Double {
        let scale = pow(10, Double(decimals))
        return (x * scale).rounded() / scale + 0
    }
}

extension EditControl {
    public static let exposure = EditControl("Exposure", .light, range: SliderRange.exposure, readout: .value(decimals: 2, unit: "EV"),
                                             "Brightness in stops, on the light before the film stock", field: \.exposure)
    public static let contrast = EditControl("Contrast", .light, "The stock's curve steeper or flatter about mid-grey", field: \.contrast)
    public static let highlights = EditControl("Highlights", .light, "The bright end pulled down (negative) or lifted, keeping its texture",
                                               field: \.highlights)
    public static let shadows = EditControl("Shadows", .light, "The dark end lifted (positive) or deepened, keeping its texture",
                                            field: \.shadows)
    public static let whites = EditControl("Whites", .light, "Where white sits: brighter (positive) or held lower", field: \.whites)
    public static let blacks = EditControl("Blacks", .light, "Where black sits: deeper (negative) or lifted", field: \.blacks)
    /// Shadows' and Highlights' share acting on the frame's areas rather than as a tone curve
    /// (`EditSettings.areaTone`; on edits from before it, on each pixel's neighbourhood). Until
    /// moved it follows the slider's strength (`FilmTuning.shadowsLocal(for:)`).
    public static let shadowsArea = EditControl("Shadows Area", title: "Shadows · Area", .light, range: SliderRange.unit, readout: .percent,
                                                "How much of Shadows moves whole dark areas (lifting or deepening them as one) rather than bending the tone curve",
                                                defaultValue: { FilmTuning.shadowsLocal(for: $0.shadows) },
                                                get: { $0.effectiveShadowsLocal }, set: { $0.shadowsLocal = $1 })
    public static let highlightsArea = EditControl("Highlights Area", title: "Highlights · Area", .light, range: SliderRange.unit, readout: .percent,
                                                   "How much of Highlights moves whole bright areas (raising them or bringing them under white) rather than bending the tone curve",
                                                   defaultValue: { FilmTuning.highlightsLocal(for: $0.highlights) },
                                                   get: { $0.effectiveHighlightsLocal }, set: { $0.highlightsLocal = $1 })
    public static let dehaze = EditControl("Dehaze", .light, track: .reversed, "Haze removed (positive) or added", field: \.dehaze)
    public static let vibrance = EditControl("Vibrance", .colour, track: .saturation,
                                             "Muted colours made more colourful, strong ones and skin less so", field: \.vibrance)
    public static let saturation = EditControl("Saturation", .colour, track: .saturation,
                                               "Every colour more or less colourful by the same proportion, brightness kept",
                                               field: \.saturation)
    public static let density = EditControl("Density", .colour,
                                            "Resolve's Color Density: rich colours made deeper and darker, as film dyes are (below 0, lighter and paler); greys untouched",
                                            field: \.colorStudio.density)
    public static let soften = EditControl("Soften", .colour, range: SliderRange.unit, "The most saturated colours eased in before the stock",
                                           defaultValue: EditSettings.defaultSoften, field: \.soften)
    /// The chosen stock's own amount (a look's, else the film stock's).
    public static let stockIntensity = EditControl("Stock Intensity", title: "Intensity", .look, range: SliderRange.unit, readout: .percent,
                                                   "The film stock mixed with Neutral: 1 is all stock, 0 none",
                                                   defaultValue: { StockChoice($0).defaultIntensity },
                                                   get: { s in s[keyPath: StockChoice(s).intensity ?? \.stockAmount] },
                                                   set: { s, v in s[keyPath: StockChoice(s).intensity ?? \.stockAmount] = v })
    public static let halation = EditControl("Halation", .look, range: SliderRange.unit, "Red glow round bright highlights, as film's",
                                             field: \.halation)
    public static let vignette = EditControl("Vignette", .look, "Corners darker (negative) or lighter", field: \.vignette)
    public static let grain = EditControl("Grain", title: "Amount", .look, range: SliderRange.unit, "Film grain amount", field: \.grain)
    public static let grainSize = EditControl("Grain Size", title: "Size", .look, range: SliderRange.unit, readout: .grainSize,
                                              "Film grain size", defaultValue: EditSettings.defaultGrainSize, field: \.grainSize)
    public static let texture = EditControl("Texture", .detail, "Fine detail (leaves, fabric, bark) brought out (positive) or softened",
                                            field: \.texture)
    public static let clarity = EditControl("Clarity", .detail, "Local contrast: structure brought out (positive) or softened",
                                            field: \.clarity)
    public static let sharpening = EditControl("Sharpening", .detail, "Edges at about a pixel: crisper (positive) or softer",
                                               field: \.sharpening)
    /// The lens's shading taken out (`LensShading`): only for a lens with a profile
    /// (`EditRenderer.Source.lensShading`); the panels hide it otherwise.
    public static let lensShading = EditControl("Vignetting Correction", title: "Vignetting", .detail, range: SliderRange.unit,
                                                "The lens's own darkening toward the corners taken out, by its Lensfun profile (1 all of it)",
                                                defaultValue: EditSettings.defaultLensShading, field: \.lensShading)
    /// The lens's distortion undone (`LensDistortion`): only for a lens with a profile
    /// (`EditSettings.distortionProfile`); the panels hide it otherwise.
    public static let lensDistortion = EditControl("Distortion Correction", title: "Distortion", .detail, range: SliderRange.unit,
                                                   "The lens's own barrel or pincushion bending of straight lines undone, by its Lensfun profile (1 all of it); the picture enlarged just enough to fill the frame",
                                                   defaultValue: EditSettings.defaultLensDistortion, field: \.lensDistortion)
    public static let lensBlur = EditControl("Lens Blur", .detail, range: SliderRange.unit, "The background blurred by its measured depth",
                                             field: \.lensBlur)
    public static let straighten = EditControl("Straighten", .geometry, range: SliderRange.straighten, readout: .value(decimals: 1, unit: "°"),
                                               "Rotation to level the horizon", field: \.shownStraighten)
    public static let vertical = EditControl("Vertical", .geometry, range: SliderRange.upright, readout: .value(decimals: 1, unit: "°"),
                                             "Converging verticals corrected", field: \.shownVertical)
    public static let horizontal = EditControl("Horizontal", .geometry, range: SliderRange.upright, readout: .value(decimals: 1, unit: "°"),
                                               "Converging horizontals corrected", field: \.shownHorizontal)
}

public enum EditControls {
    /// Every control on a photo, by section (`sectionOrder`): White Balance's only with its
    /// `source` (its as-shot values place them).
    public static func all(for source: EditRenderer.Source?) -> [EditControl] {
        let controls = wholeFrame + (source.map(whiteBalance) ?? []) + faces
        return sectionOrder.flatMap { section in controls.filter { $0.section == section } }
    }

    /// The sections, in the order the panels show them.
    static let sectionOrder: [EditSettings.Group] = [.light, .whiteBalance, .colour, .look, .detail, .geometry, .faces]

    /// Every control's name, whatever the photo: to refuse a wrong one before the photo is read.
    public static let names: Set<String> = Set(((wholeFrame + faces).map(\.name) + whiteBalanceNames).map { $0.lowercased() })

    /// White Balance's names: its controls need a photo (`whiteBalance`), these don't.
    private static let whiteBalanceNames = ["Temperature", "Tint"]

    /// Temperature and Tint, placed by the photo's as-shot white balance.
    public static func whiteBalance(_ source: EditRenderer.Source) -> [EditControl] { [temperature(source), tint(source)] }

    /// White Balance's Temperature in kelvin (Claude's; the panels' slider is in mireds from as
    /// shot), as shot again at its slider's middle (`EditRenderer.Source.storedTemperature`).
    public static func temperature(_ source: EditRenderer.Source) -> EditControl {
        let ends = [source.temperature(atSlider: -1), source.temperature(atSlider: 1)]
        let asShot = source.asShotTemperature
        return EditControl(whiteBalanceNames[0], .whiteBalance, range: ends.min()!...ends.max()!, readout: .kelvin, track: .temperature,
                           "The white balance in kelvin: higher makes the picture warmer, lower cooler. Starts as shot (\(Int(asShot)) K)",
                           defaultValue: { _ in asShot },
                           get: { source.temperature(of: $0) }, set: { s, k in s.temperature = source.storedTemperature(k) })
    }

    /// White Balance's Tint as its slider (−1…1 from as shot), the panels' and Claude's.
    public static func tint(_ source: EditRenderer.Source) -> EditControl {
        EditControl(whiteBalanceNames[1], .whiteBalance, track: .tint, "Greener (negative) or more magenta (positive), from as shot",
                    get: { source.tintSlider(source.tint(of: $0)) },
                    set: { s, v in s.tint = source.storedTint(source.tint(atSlider: v)) })
    }

    /// Whether an edit has `control`: Vignetting and Distortion only for a lens with a profile of
    /// each (`EditSettings.shadingProfile`, `distortionProfile`; the panels hide them otherwise);
    /// every other control always.
    public static func isAvailable(_ control: EditControl, settings: EditSettings) -> Bool {
        switch control.name {
        case EditControl.lensShading.name: return settings.shadingProfile != nil
        case EditControl.lensDistortion.name: return settings.distortionProfile != nil
        default: return true
        }
    }

    /// The whole-frame sliders, in the panels' order within each section.
    public static let wholeFrame: [EditControl] = [
        .exposure, .contrast, .highlights, .highlightsArea, .shadows, .shadowsArea, .whites, .blacks, .dehaze,
        .vibrance, .saturation, .density, .soften,
        .stockIntensity, .halation, .vignette, .grain, .grainSize,
        .texture, .clarity, .sharpening, .lensShading, .lensDistortion, .lensBlur,
        .straighten, .vertical, .horizontal,
    ]

    /// Face Enhance's, from the list the renderer, paste and both editors share
    /// (`PortraitControl.faceControls`): a new one is here as soon as it's there.
    /// All's value (every face's), read and set as the editors' Portrait sliders do it.
    private static let faces: [EditControl] = PortraitControl.faceControls.map { c in
        EditControl(c.faceTitle ?? c.rawValue, .faces, range: c.range, faceHelp[c] ?? "",
                    get: { $0.allValue(c) }, set: { $0.setValue(c, $1) })
    }

    static let faceHelp: [PortraitControl: String] = [
        .faceSkin: "Redness on the skin evened, its light left alone (all faces)",
        .faceBlemishes: "Small red patches healed from the skin round them",
        .faceBrowShadow: "Skin above the eye line evened toward the face round it (light only: a deep socket)",
        .faceUnderEyes: "Skin below the eyes evened toward the face round it (light and colour: dark under-eyes)",
        .faceEyeWhites: "The whites of the eyes whiter and brighter",
        .faceIris: "The irises livelier (saturation and a little sharpening)",
        .faceLips: "The lips livelier",
        .faceTeeth: "The teeth whiter",
        .faceHairDefinition: "The hair's strands brought out (texture, sharpening and clarity in the hair)",
        .faceHairColor: "The hair's colour richer",
    ]

    /// Every control on `settings`, with `start` (what Reset goes back to on this photo).
    /// `section` narrows it to one section, by its title or id (case ignored); `changedOnly` to those moved off `start`.
    public static func describe(_ settings: EditSettings, start: EditSettings, source: EditRenderer.Source?,
                                section: String? = nil, changedOnly: Bool = false) -> JSONValue {
        let rows = all(for: source).lazy
            .filter { c in section.map { asked in [c.section.title, c.section.rawValue].contains { $0.caseInsensitiveCompare(asked) == .orderedSame } } ?? true }
            .map { c in (c, value: c.get(settings), start: c.get(start)) }
            .filter { !changedOnly || abs($0.value - $0.start) > 0.001 }
        return .array(rows.map { c, value, start in
            var o: [String: JSONValue] = [
                "name": .string(c.name), "section": .string(c.section.title),
                "value": .rounded(value), "start": .rounded(start),
                "min": .rounded(c.range.lowerBound), "max": .rounded(c.range.upperBound),
                "help": .string(c.help),
            ]
            if let unit = c.unit { o["unit"] = .string(unit) }
            return .object(o)
        })
    }

    /// The control called `name` (case ignored) on a photo with `source`.
    public static func named(_ name: String, source: EditRenderer.Source?) -> EditControl? {
        named(name, in: all(for: source))
    }

    private static func named(_ name: String, in controls: [EditControl]) -> EditControl? {
        controls.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// One slider moved by `apply`: from, to (in its range), and what was asked if that wasn't.
    public struct Change: Sendable {
        public let control: EditControl
        public var name: String { control.name }
        public let from: Double
        public let to: Double
        public let asked: Double
        public var clamped: Bool { abs(asked - to) > 1e-9 }
    }

    /// `settings` with each control set as the panel's slider would, in order, each value
    /// brought into its slider's range.
    public static func apply(_ changes: [(control: EditControl, value: Double)], to settings: EditSettings)
        -> (settings: EditSettings, changes: [Change]) {
        var s = settings
        let made = changes.map { c, asked in
            let from = c.get(s), to = asked.clamped(to: c.range)
            c.set(&s, to)
            return Change(control: c, from: from, to: to, asked: asked)
        }
        return (s, made)
    }

    /// The sections' titles, in the order the controls come.
    public static let sections: [String] = sectionOrder.map(\.title)
}

/// The histogram as numbers Claude can reason about (`get_scopes`): per channel the mean,
/// percentiles and how much is clipped at each end, on the 0–255 sRGB-encoded scale; and luma
/// in 16 coarse bins, as percentages of the picture.
public enum HistogramSummary {
    public static func describe(_ h: Scopes.Histogram) -> JSONValue {
        func channel(_ bins: [UInt32]) -> JSONValue {
            let total = Double(bins.reduce(0) { $0 + UInt64($1) })
            guard total > 0 else { return .null }
            let mean = bins.enumerated().reduce(0.0) { $0 + Double($1.offset) * Double($1.element) } / total
            return [
                "mean": .rounded(mean, 1),
                "p1": .int(percentile(bins, 0.01, total)), "p5": .int(percentile(bins, 0.05, total)),
                "p50": .int(percentile(bins, 0.5, total)),
                "p95": .int(percentile(bins, 0.95, total)), "p99": .int(percentile(bins, 0.99, total)),
                "clippedBlackPercent": .rounded(Double(bins.first ?? 0) / total * 100, 2),
                "clippedWhitePercent": .rounded(Double(bins.last ?? 0) / total * 100, 2),
            ]
        }
        let total = Double(h.luma.reduce(0) { $0 + UInt64($1) })
        let coarse: [JSONValue] = stride(from: 0, to: Scopes.Histogram.bins, by: 16).map { start in
            let n = h.luma[start..<min(start + 16, h.luma.count)].reduce(0) { $0 + UInt64($1) }
            return .rounded(total > 0 ? Double(n) / total * 100 : 0, 1)
        }
        return [
            "scale": "0-255, sRGB-encoded (as the editor's histogram)",
            "luma": channel(h.luma), "red": channel(h.red), "green": channel(h.green), "blue": channel(h.blue),
            "lumaPercentIn16Bins": .array(coarse),
        ]
    }

    /// The level at or below which `fraction` of the pixels fall.
    static func percentile(_ bins: [UInt32], _ fraction: Double, _ total: Double) -> Int {
        var seen = 0.0
        for (level, n) in bins.enumerated() {
            seen += Double(n)
            if seen >= fraction * total { return level }
        }
        return bins.count - 1
    }
}

/// Pictures for Claude: scaled to fit a long edge and encoded as JPEG.
public enum MCPImages {
    /// `image` no larger than `longEdge` on its long side (never enlarged), as sRGB JPEG.
    public static func jpeg(_ image: CGImage, longEdge: Int) -> (data: Data, width: Int, height: Int)? {
        guard let picture = ImageLoading.thumbnail(of: image, maxPixelSize: longEdge, space: CGColorSpace(name: CGColorSpace.sRGB)!),
              let data = LocalFiles.jpegData(picture) else { return nil }
        return (data, picture.width, picture.height)
    }
}
