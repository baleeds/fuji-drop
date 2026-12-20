import CoreGraphics
import Foundation

/// What Claude measures (docs/CLAUDE-TOOLS-PLAN.md, "Measuring a mask or a person"): the whole
/// picture, a mask, or a person (or everyone), all of them or only their skin. get_scopes' and
/// preview_changes' `targets`.
public struct ScopeTarget: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case whole
        /// A layer's id or a found region's name, as list_masks gives them.
        case mask(String)
        case person(AskedChange.Person, skinOnly: Bool)
    }

    public let kind: Kind

    public init(_ kind: Kind) { self.kind = kind }

    public static let most = 6

    /// A tool's `targets` as asked: none given is the whole picture. A mask and a person together,
    /// or skin_only without a person, are refused here, before the owner is asked.
    public static func parse(_ args: JSONValue) throws -> [ScopeTarget] {
        guard let value = args["targets"], value != .null else { return [ScopeTarget(.whole)] }
        guard case .array(let items) = value, !items.isEmpty else {
            throw MCPToolError("targets is a list of {} (the whole picture), {mask}, or {person, skin_only}")
        }
        guard items.count <= most else { throw MCPToolError("At most \(most) targets at a time") }
        return try items.map { item in
            let mask = item["mask"]?.string
            let person = try AskedChange.Person.parse(item["person"])
            let skinOnly = item["skin_only"]?.bool == true
            if mask != nil, person != nil { throw MCPToolError("A target has a mask or a person, not both") }
            if let person { return ScopeTarget(.person(person, skinOnly: skinOnly)) }
            if skinOnly { throw MCPToolError("skin_only goes with person") }
            if let mask { return ScopeTarget(.mask(mask)) }
            return ScopeTarget(.whole)
        }
    }

    /// What it measures through on the photo: its title, and the mask whose coverage weighs each
    /// pixel (nil: every pixel, all the same) with the person whose share of it counts (a face's
    /// index, `MaskOverlay.coverage(of:person:)`). Masks are as list_masks names them: a layer by
    /// id; a found region's name is its layer, if the edit has one, else the region as found.
    public func resolve(settings: EditSettings, masks: EditMasks?, masksFinding: Bool,
                        faces: [PortraitFace]) throws -> (title: String, mask: Mask?, person: Int?) {
        func found(_ region: MaskRegion, otherwise: String) throws {
            guard masks?.has(region) == true else {
                throw MCPToolError(masksFinding ? "The photo's masks are still being found. Try again in a moment." : otherwise)
            }
        }
        let noOne = "No people were found in this photo."
        switch kind {
        case .whole:
            return ("Whole picture", nil, nil)
        case .mask(let m):
            if let id = UUID(uuidString: m), let i = settings.layerIndex(id: id) {
                let layer = settings.layers[i]
                return ("Mask: \(layer.title)", layer, nil)
            }
            guard let region = ClaudeMasks.region(named: m) else {
                throw MCPToolError("Not a mask: \(m). Use a layer's id or a found region's name from list_masks (for people, use person).")
            }
            if let i = settings.layerIndex(region) {
                let layer = settings.layers[i]
                return ("Mask: \(layer.title)", layer, nil)
            }
            try found(region, otherwise: "\(region.title) wasn't found in this photo: list_masks lists the regions found.")
            return ("\(region.title) (found, no layer)", Mask(region), nil)
        case .person(let person, let skinOnly):
            let region: MaskRegion = skinOnly ? .skin : .person
            guard case .number(let n) = person else {
                try found(region, otherwise: noOne)
                return (skinOnly ? "Everyone's skin" : "Everyone", Mask(region), nil)
            }
            let face = try ClaudePeople.face(n, in: faces, masksFinding: masksFinding)
            try found(region, otherwise: noOne)
            guard masks?.peopleSplit != nil else {
                throw MCPToolError(masksFinding
                    ? "The photo's people are still being told apart. Try again in a moment."
                    : "Person \(n) can't be measured on their own on this photo: use person \"all\".")
            }
            return (skinOnly ? "Person \(n)'s skin" : "Person \(n)", Mask(region), face.index)
        }
    }
}

/// The scopes' numbers over a picture with each pixel weighed by a mask's coverage, so a soft
/// edge counts as much as it's there.
public enum WeightedScopes {
    public struct Measurement: Sendable, Equatable {
        /// Weighted counts (a pixel the mask fully covers counts 255).
        public var histogram: Scopes.Histogram
        /// How much of the area measured the weight covers, 0…1.
        public var coverage: Double
        /// Weighted means: linear luminance, and Cb, Cr and chroma of the encoded values.
        public var meanLinearY: Double
        public var meanCb: Double
        public var meanCr: Double
        public var meanChroma: Double
    }

    /// The measured picture's long side: plenty for a histogram, and quick.
    public static let longEdge = 512

    /// `picture`, all of it or `region` (normalized, top-left origin), each pixel weighed by
    /// `weight`'s alpha (nil: all the same). `weight` covers the same picture, at any size.
    public static func measure(_ picture: CGImage, weight: CGImage?, region: CGRect? = nil,
                               longEdge: Int = longEdge) -> Measurement? {
        func cropped(_ image: CGImage) -> CGImage? {
            guard let region else { return image }
            let w = Double(image.width), h = Double(image.height)
            let r = CGRect(x: region.minX * w, y: region.minY * h, width: region.width * w, height: region.height * h)
                .integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
            guard !r.isNull, r.width >= 1, r.height >= 1 else { return nil }
            return image.cropping(to: r)
        }
        guard let shown = cropped(picture) else { return nil }
        let scale = min(1, Double(longEdge) / Double(max(shown.width, shown.height)))
        let width = max(1, Int((Double(shown.width) * scale).rounded()))
        let height = max(1, Int((Double(shown.height) * scale).rounded()))
        guard let pixels = rgba(shown, width: width, height: height) else { return nil }
        var weights: [UInt8]?
        if let weight {
            guard let w = cropped(weight).flatMap({ rgba($0, width: width, height: height) }) else { return nil }
            weights = w
        }

        let linear = (0..<256).map { SRGB.decode(Double($0) / 255) }
        var red = [UInt32](repeating: 0, count: Scopes.Histogram.bins), green = red, blue = red, luma = red
        var total = 0.0, sumY = 0.0, sumCb = 0.0, sumCr = 0.0, sumChroma = 0.0
        for i in 0..<(width * height) {
            let o = i * 4
            let w = weights.map { UInt32($0[o + 3]) } ?? 255
            guard w > 0 else { continue }
            // Opaque as rendered; unpremultiplied all the same, should an edge be partly clear.
            let a = Int(pixels[o + 3])
            guard a > 0 else { continue }
            func channel(_ c: UInt8) -> Int { a == 255 ? Int(c) : min(255, Int(c) * 255 / a) }
            let (r, g, b) = (channel(pixels[o]), channel(pixels[o + 1]), channel(pixels[o + 2]))
            let c = Scopes.ycbcr(Double(r) / 255, Double(g) / 255, Double(b) / 255)
            red[r] &+= w
            green[g] &+= w
            blue[b] &+= w
            luma[min(255, max(0, Int(c.y * 255 + 0.5)))] &+= w
            let wd = Double(w)
            total += wd
            sumY += wd * SRGB.luma(linear[r], linear[g], linear[b])
            sumCb += wd * c.cb
            sumCr += wd * c.cr
            sumChroma += wd * (c.cb * c.cb + c.cr * c.cr).squareRoot()
        }
        let n = max(total, 1)
        return Measurement(histogram: Scopes.Histogram(red: red, green: green, blue: blue, luma: luma),
                           coverage: total / (255 * Double(width * height)),
                           meanLinearY: sumY / n, meanCb: sumCb / n, meanCr: sumCr / n, meanChroma: sumChroma / n)
    }

    /// How much of the picture `weight` covers (its mean alpha, 0…1), measured at `longEdge`.
    public static func coverage(_ weight: CGImage, longEdge: Int = 128) -> Double? {
        let scale = min(1, Double(longEdge) / Double(max(weight.width, weight.height)))
        let width = max(1, Int((Double(weight.width) * scale).rounded()))
        let height = max(1, Int((Double(weight.height) * scale).rounded()))
        guard let pixels = rgba(weight, width: width, height: height) else { return nil }
        let total = stride(from: 3, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1]) }
        return Double(total) / (255 * Double(width * height))
    }

    /// Hue in degrees counter-clockwise from +Cb, as the vectorscope draws it (0…360).
    static func hue(cb: Double, cr: Double) -> Double {
        let h = atan2(cr, cb) * 180 / .pi
        return h < 0 ? h + 360 : h
    }

    /// `m` as numbers for Claude: get_scopes' histogram numbers, and how much is measured, its
    /// brightness in stops from mid grey, and its mean colour against the skin-tone line.
    public static func describe(_ m: Measurement) -> JSONValue {
        guard m.coverage > 0, case .object(var o) = HistogramSummary.describe(m.histogram) else {
            return ["coveragePercent": 0, "note": "It covers none of the area measured."]
        }
        o["coveragePercent"] = .rounded(m.coverage * 100, 1)
        if m.meanLinearY > 0 {
            o["meanStopsFromMidGray"] = .rounded(log2(m.meanLinearY / 0.18), 2)
        }
        let hue = hue(cb: m.meanCb, cr: m.meanCr)
        var offset = (hue - Scopes.skinToneAngle).truncatingRemainder(dividingBy: 360)
        if offset > 180 { offset -= 360 } else if offset < -180 { offset += 360 }
        // The vectorscope's edge is a chroma of 0.5.
        let ofMean = (m.meanCb * m.meanCb + m.meanCr * m.meanCr).squareRoot()
        o["color"] = [
            "hueDegrees": .rounded(hue, 0),
            "saturationPercent": .rounded(ofMean / 0.5 * 100, 1),
            "meanPixelSaturationPercent": .rounded(m.meanChroma / 0.5 * 100, 1),
            "skinLineOffsetDegrees": .rounded(offset, 0),
        ]
        return .object(o)
    }

    /// What the numbers mean, once per result.
    public static let note = "Weighted by each target's mask: a soft edge counts as much as it's there. coveragePercent: how much of the area measured it covers. meanStopsFromMidGray: mean linear luminance in stops from 18% grey (0 is mid grey, −1 a stop darker). color: the mean colour as the vectorscope places it: hueDegrees counter-clockwise from +Cb (red ≈ 103, yellow ≈ 175, blue ≈ 355), saturationPercent of the mean colour and meanPixelSaturationPercent of each pixel (100 is the vectorscope's edge), skinLineOffsetDegrees from the skin-tone line at 123° (negative is redder or more magenta, positive yellower or greener; it only means much when saturation isn't near 0)."

    /// `image` drawn into sRGB RGBA, premultiplied, `width` × `height`, top row first.
    static func rgba(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: SRGB.space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? data : nil
    }
}
