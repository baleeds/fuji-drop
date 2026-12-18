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

    public init(_ name: String, _ section: EditSettings.Group, range: ClosedRange<Double> = SliderRange.standard, unit: String? = nil,
                _ help: String, get: @escaping @Sendable (EditSettings) -> Double) {
        self.name = name
        self.section = section
        self.range = range
        self.unit = unit
        self.help = help
        self.get = get
    }
}

public enum EditControls {
    public static let all: [EditControl] = wholeFrame + faces

    private static let wholeFrame: [EditControl] = [
        EditControl("Exposure", .light, range: SliderRange.exposure, unit: "EV",
                    "Brightness in stops, on the light before the film stock", get: { $0.exposure }),
        EditControl("Contrast", .light, "The stock's curve steeper or flatter about mid-grey", get: { $0.contrast }),
        EditControl("Highlights", .light, "The bright end pulled down (negative) or lifted, keeping its texture", get: { $0.highlights }),
        EditControl("Shadows", .light, "The dark end lifted (positive) or deepened, keeping its texture", get: { $0.shadows }),
        EditControl("Whites", .light, "Where white sits: brighter (positive) or held lower", get: { $0.whites }),
        EditControl("Blacks", .light, "Where black sits: deeper (negative) or lifted", get: { $0.blacks }),
        EditControl("Dehaze", .light, "Haze removed (positive) or added", get: { $0.dehaze }),
        EditControl("Vibrance", .colour, "Muted colours made more colourful, strong ones and skin less so", get: { $0.vibrance }),
        EditControl("Saturation", .colour, "Every colour more or less colourful by the same proportion, brightness kept",
                    get: { $0.saturation }),
        EditControl("Density", .colour,
                    "Resolve's Color Density: rich colours made deeper and darker, as film dyes are (below 0, lighter and paler); greys untouched",
                    get: { $0.colorStudio.density }),
        EditControl("Soften", .colour, range: SliderRange.unit, "The most saturated colours eased in before the stock",
                    get: { $0.soften }),
        EditControl("Stock Intensity", .look, range: SliderRange.unit, "The film stock mixed with Neutral: 1 is all stock, 0 none",
                    get: { s in StockChoice(s).intensity.map { s[keyPath: $0] } ?? s.stockAmount }),
        EditControl("Halation", .look, range: SliderRange.unit, "Red glow round bright highlights, as film's", get: { $0.halation }),
        EditControl("Vignette", .look, "Corners darker (negative) or lighter", get: { $0.vignette }),
        EditControl("Grain", .look, range: SliderRange.unit, "Film grain amount", get: { $0.grain }),
        EditControl("Grain Size", .look, range: SliderRange.unit, "Film grain size", get: { $0.grainSize }),
        EditControl("Texture", .detail, "Fine detail (leaves, fabric, bark) brought out (positive) or softened", get: { $0.texture }),
        EditControl("Clarity", .detail, "Local contrast: structure brought out (positive) or softened", get: { $0.clarity }),
        EditControl("Sharpening", .detail, "Edges at about a pixel: crisper (positive) or softer", get: { $0.sharpening }),
        EditControl("Lens Blur", .detail, range: SliderRange.unit, "The background blurred by its measured depth", get: { $0.lensBlur }),
        EditControl("Straighten", .geometry, range: SliderRange.straighten, unit: "°", "Rotation to level the horizon",
                    get: { $0.shownStraighten }),
        EditControl("Vertical", .geometry, range: SliderRange.upright, unit: "°", "Converging verticals corrected",
                    get: { $0.shownVertical }),
        EditControl("Horizontal", .geometry, range: SliderRange.upright, unit: "°", "Converging horizontals corrected",
                    get: { $0.shownHorizontal }),
    ]

    /// Face Enhance's, from the list the renderer, paste and both editors share
    /// (`PortraitControl.faceControls`): a new one is here as soon as it's there.
    private static let faces: [EditControl] = PortraitControl.faceControls.compactMap { c in
        guard let path = c.face, let title = c.faceTitle else { return nil }
        nonisolated(unsafe) let field = path
        return EditControl(title, .faces, range: c.range, faceHelp[c] ?? "", get: { $0[keyPath: field] })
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
        let wanted = all.filter { c in
            (section.map { asked in [c.section.title, c.section.rawValue].contains { $0.caseInsensitiveCompare(asked) == .orderedSame } } ?? true)
                && (!changedOnly || abs(c.get(settings) - c.get(start)) > 0.001)
        }
        return .array(wanted.map { c in
            var o: [String: JSONValue] = [
                "name": .string(c.name), "section": .string(c.section.title),
                "value": .rounded(c.get(settings)), "start": .rounded(c.get(start)),
                "min": .rounded(c.range.lowerBound), "max": .rounded(c.range.upperBound),
                "help": .string(c.help),
            ]
            if let unit = c.unit { o["unit"] = .string(unit) }
            return .object(o)
        })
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
