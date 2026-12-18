import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The editor's whole-frame sliders as Claude sees them (the Mac's MCP tools): a name as the
/// panel shows it, its section, range and unit, what it does, and how to read it from an edit.
/// Masks, ranges, curves and per-person values aren't here: they need more than a number.
public struct EditControl: Sendable {
    public let name: String
    public let section: String
    public let range: ClosedRange<Double>
    public let unit: String?
    public let help: String
    public let get: @Sendable (EditSettings) -> Double

    public init(_ name: String, _ section: String, range: ClosedRange<Double> = SliderRange.standard, unit: String? = nil,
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
    public static let all: [EditControl] = [
        EditControl("Exposure", "Light", range: SliderRange.exposure, unit: "EV",
                    "Brightness in stops, on the light before the film stock", get: { $0.exposure }),
        EditControl("Contrast", "Light", "The stock's curve steeper or flatter about mid-grey", get: { $0.contrast }),
        EditControl("Highlights", "Light", "The bright end pulled down (negative) or lifted, keeping its texture", get: { $0.highlights }),
        EditControl("Shadows", "Light", "The dark end lifted (positive) or deepened, keeping its texture", get: { $0.shadows }),
        EditControl("Whites", "Light", "Where white sits: brighter (positive) or held lower", get: { $0.whites }),
        EditControl("Blacks", "Light", "Where black sits: deeper (negative) or lifted", get: { $0.blacks }),
        EditControl("Dehaze", "Light", "Haze removed (positive) or added", get: { $0.dehaze }),
        EditControl("Vibrance", "Colour", "Muted colours made more colourful, strong ones and skin less so", get: { $0.vibrance }),
        EditControl("Saturation", "Colour", "Every colour more or less colourful by the same proportion, brightness kept",
                    get: { $0.saturation }),
        EditControl("Density", "Colour",
                    "Resolve's Color Density: rich colours made deeper and darker, as film dyes are (below 0, lighter and paler); greys untouched",
                    get: { $0.colorStudio.density }),
        EditControl("Soften", "Colour", range: SliderRange.unit, "The most saturated colours eased in before the stock",
                    get: { $0.soften }),
        EditControl("Stock Intensity", "Film", range: SliderRange.unit, "The film stock mixed with Neutral: 1 is all stock, 0 none",
                    get: { $0.stockAmount }),
        EditControl("Halation", "Effects", range: SliderRange.unit, "Red glow round bright highlights, as film's", get: { $0.halation }),
        EditControl("Vignette", "Effects", "Corners darker (negative) or lighter", get: { $0.vignette }),
        EditControl("Grain", "Effects", range: SliderRange.unit, "Film grain amount", get: { $0.grain }),
        EditControl("Grain Size", "Effects", range: SliderRange.unit, "Film grain size", get: { $0.grainSize }),
        EditControl("Texture", "Detail", "Fine detail (leaves, fabric, bark) brought out (positive) or softened", get: { $0.texture }),
        EditControl("Clarity", "Detail", "Local contrast: structure brought out (positive) or softened", get: { $0.clarity }),
        EditControl("Sharpening", "Detail", "Edges at about a pixel: crisper (positive) or softer", get: { $0.sharpening }),
        EditControl("Lens Blur", "Detail", range: SliderRange.unit, "The background blurred by its measured depth", get: { $0.lensBlur }),
        EditControl("Straighten", "Geometry", range: SliderRange.straighten, unit: "°", "Rotation to level the horizon",
                    get: { $0.shownStraighten }),
        EditControl("Vertical", "Geometry", range: SliderRange.upright, unit: "°", "Converging verticals corrected",
                    get: { $0.shownVertical }),
        EditControl("Horizontal", "Geometry", range: SliderRange.upright, unit: "°", "Converging horizontals corrected",
                    get: { $0.shownHorizontal }),
        EditControl("Smooth Skin", "Portrait", range: SliderRange.unit, "Redness on the skin evened, its light left alone (all faces)",
                    get: { $0.faceSkin }),
        EditControl("Blemishes", "Portrait", range: SliderRange.unit, "Small red patches healed from the skin round them",
                    get: { $0.faceBlemishes }),
        EditControl("Brow Shadow", "Portrait", range: SliderRange.unit, "Skin above the eye line evened toward the face round it (light only: a deep socket)", get: { $0.faceBrowShadow }),
        EditControl("Under Eyes", "Portrait", range: SliderRange.unit, "Skin below the eyes evened toward the face round it (light and colour: dark under-eyes)", get: { $0.faceUnderEyes }),
        EditControl("Eye Whites", "Portrait", range: SliderRange.unit, "The whites of the eyes whiter and brighter", get: { $0.faceEyeWhites }),
        EditControl("Iris", "Portrait", range: SliderRange.unit, "The irises livelier (saturation and a little sharpening)", get: { $0.faceIris }),
        EditControl("Lips", "Portrait", range: SliderRange.unit, "The lips livelier", get: { $0.faceLips }),
        EditControl("Teeth", "Portrait", range: SliderRange.unit, "The teeth whiter", get: { $0.faceTeeth }),
        EditControl("Hair Definition", "Portrait", range: SliderRange.unit, "The hair's strands brought out (texture, sharpening and clarity in the hair)", get: { $0.faceHairDefinition }),
        EditControl("Hair Color", "Portrait", range: SliderRange.unit, "The hair's colour richer", get: { $0.faceHairColor }),
    ]

    /// Every control on `settings`, with `start` (what Reset goes back to on this photo).
    /// `section` narrows it to one section (case ignored); `changedOnly` to those moved off `start`.
    public static func describe(_ settings: EditSettings, start: EditSettings, section: String? = nil,
                                changedOnly: Bool = false) -> JSONValue {
        let wanted = all.filter { c in
            (section.map { c.section.caseInsensitiveCompare($0) == .orderedSame } ?? true)
                && (!changedOnly || abs(c.get(settings) - c.get(start)) > 0.001)
        }
        return .array(wanted.map { c in
            var o: [String: JSONValue] = [
                "name": .string(c.name), "section": .string(c.section),
                "value": .rounded(c.get(settings)), "start": .rounded(c.get(start)),
                "min": .rounded(c.range.lowerBound), "max": .rounded(c.range.upperBound),
                "help": .string(c.help),
            ]
            if let unit = c.unit { o["unit"] = .string(unit) }
            return .object(o)
        })
    }

    public static var sections: [String] {
        all.reduce(into: [String]()) { if !$0.contains($1.section) { $0.append($1.section) } }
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
    public static func jpeg(_ image: CGImage, longEdge: Int, quality: Double = 0.85) -> (data: Data, width: Int, height: Int)? {
        let scale = min(1, Double(longEdge) / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        var picture = image
        if w != image.width || h != image.height {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let scaled = context.makeImage() else { return nil }
            picture = scaled
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, picture, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data, w, h)
    }
}
