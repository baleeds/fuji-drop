import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The editor's whole-frame sliders as Claude sees them (the Mac's MCP tools): a name as the
/// panel shows it, its section (the group paste and presets use, `EditSettings.Group`), range and
/// unit, what it does, and how to read it from an edit.
/// Masks, ranges, curves and per-person values aren't here: they need more than a number.
public struct EditControl: Sendable {
    public let name: String
    public let section: EditSettings.Group
    public let range: ClosedRange<Double>
    public let unit: String?
    public let help: String
    public let get: @Sendable (EditSettings) -> Double
    /// Sets it on an edit, as the panel's slider does (the value already in range).
    public let set: @Sendable (inout EditSettings, Double) -> Void

    public init(_ name: String, _ section: EditSettings.Group, range: ClosedRange<Double> = SliderRange.standard, unit: String? = nil,
                _ help: String, get: @escaping @Sendable (EditSettings) -> Double,
                set: @escaping @Sendable (inout EditSettings, Double) -> Void) {
        self.name = name
        self.section = section
        self.range = range
        self.unit = unit
        self.help = help
        self.get = get
        self.set = set
    }

    /// One field of the edit.
    public init(_ name: String, _ section: EditSettings.Group, range: ClosedRange<Double> = SliderRange.standard, unit: String? = nil,
                _ help: String, field: WritableKeyPath<EditSettings, Double>) {
        nonisolated(unsafe) let field = field
        self.init(name, section, range: range, unit: unit, help, get: { $0[keyPath: field] }, set: { $0[keyPath: field] = $1 })
    }
}

public enum EditControls {
    public static let all: [EditControl] = wholeFrame + faces

    private static let wholeFrame: [EditControl] = [
        EditControl("Exposure", .light, range: SliderRange.exposure, unit: "EV",
                    "Brightness in stops, on the light before the film stock", field: \.exposure),
        EditControl("Contrast", .light, "The stock's curve steeper or flatter about mid-grey", field: \.contrast),
        EditControl("Highlights", .light, "The bright end pulled down (negative) or lifted, keeping its texture", field: \.highlights),
        EditControl("Shadows", .light, "The dark end lifted (positive) or deepened, keeping its texture", field: \.shadows),
        EditControl("Whites", .light, "Where white sits: brighter (positive) or held lower", field: \.whites),
        EditControl("Blacks", .light, "Where black sits: deeper (negative) or lifted", field: \.blacks),
        EditControl("Dehaze", .light, "Haze removed (positive) or added", field: \.dehaze),
        EditControl("Vibrance", .colour, "Muted colours made more colourful, strong ones and skin less so", field: \.vibrance),
        EditControl("Saturation", .colour, "Every colour more or less colourful by the same proportion, brightness kept",
                    field: \.saturation),
        EditControl("Density", .colour,
                    "Resolve's Color Density: rich colours made deeper and darker, as film dyes are (below 0, lighter and paler); greys untouched",
                    field: \.colorStudio.density),
        EditControl("Soften", .colour, range: SliderRange.unit, "The most saturated colours eased in before the stock",
                    field: \.soften),
        EditControl("Stock Intensity", .look, range: SliderRange.unit, "The film stock mixed with Neutral: 1 is all stock, 0 none",
                    get: { s in s[keyPath: StockChoice(s).intensity ?? \.stockAmount] },
                    set: { s, v in s[keyPath: StockChoice(s).intensity ?? \.stockAmount] = v }),
        EditControl("Halation", .look, range: SliderRange.unit, "Red glow round bright highlights, as film's", field: \.halation),
        EditControl("Vignette", .look, "Corners darker (negative) or lighter", field: \.vignette),
        EditControl("Grain", .look, range: SliderRange.unit, "Film grain amount", field: \.grain),
        EditControl("Grain Size", .look, range: SliderRange.unit, "Film grain size", field: \.grainSize),
        EditControl("Texture", .detail, "Fine detail (leaves, fabric, bark) brought out (positive) or softened", field: \.texture),
        EditControl("Clarity", .detail, "Local contrast: structure brought out (positive) or softened", field: \.clarity),
        EditControl("Sharpening", .detail, "Edges at about a pixel: crisper (positive) or softer", field: \.sharpening),
        EditControl("Lens Blur", .detail, range: SliderRange.unit, "The background blurred by its measured depth", field: \.lensBlur),
        EditControl("Straighten", .geometry, range: SliderRange.straighten, unit: "°", "Rotation to level the horizon",
                    field: \.shownStraighten),
        EditControl("Vertical", .geometry, range: SliderRange.upright, unit: "°", "Converging verticals corrected",
                    field: \.shownVertical),
        EditControl("Horizontal", .geometry, range: SliderRange.upright, unit: "°", "Converging horizontals corrected",
                    field: \.shownHorizontal),
    ]

    /// Face Enhance's, from the list the renderer, paste and both editors share
    /// (`PortraitControl.faceControls`): a new one is here as soon as it's there.
    /// All's value (every face's), read and set as the editors' Portrait sliders do it.
    private static let faces: [EditControl] = PortraitControl.faceControls.map { c in
        EditControl(c.faceTitle ?? c.rawValue, .faces, range: c.range, faceHelp[c] ?? "",
                    get: { $0.allValue(c) }, set: { $0.setValue(c, $1) })
    }

    private static let faceHelp: [PortraitControl: String] = [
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
    public static func describe(_ settings: EditSettings, start: EditSettings, section: String? = nil,
                                changedOnly: Bool = false) -> JSONValue {
        let rows = all.lazy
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

    /// The control called `name` (case ignored).
    public static func named(_ name: String) -> EditControl? {
        all.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// One slider moved by `apply`: from, to (in its range), and what was asked if that wasn't.
    public struct Change: Sendable, Equatable {
        public let name: String
        public let from: Double
        public let to: Double
        public let asked: Double
        public var clamped: Bool { abs(asked - to) > 1e-9 }
    }

    /// Each `(name, value)`'s control, in order, and the names that aren't one: looked up once,
    /// before anything is set (or the owner asked).
    public static func resolve(_ asked: [(name: String, value: Double)])
        -> (changes: [(control: EditControl, value: Double)], unknown: [String]) {
        var changes: [(control: EditControl, value: Double)] = [], unknown: [String] = []
        for (name, value) in asked {
            if let c = named(name) { changes.append((c, value)) } else { unknown.append(name) }
        }
        return (changes, unknown)
    }

    /// `settings` with each control set as the panel's slider would, in order, each value
    /// brought into its slider's range.
    public static func apply(_ changes: [(control: EditControl, value: Double)], to settings: EditSettings)
        -> (settings: EditSettings, changes: [Change]) {
        var s = settings
        let made = changes.map { c, asked in
            let from = c.get(s), to = asked.clamped(to: c.range)
            c.set(&s, to)
            return Change(name: c.name, from: from, to: to, asked: asked)
        }
        return (s, made)
    }

    /// The sections' titles, in the order the controls come.
    public static var sections: [String] {
        all.reduce(into: [String]()) { if !$0.contains($1.section.title) { $0.append($1.section.title) } }
    }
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
