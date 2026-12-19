import CoreGraphics
import CoreText
import Foundation

// Claude's changes beyond the whole-frame sliders (docs/CLAUDE-TOOLS-PLAN.md): a mask's sliders
// and Portrait's, All's or one person's. Each is made an `EditControl` on the fly, addressing one
// layer or one person, so preview, proposal, the panel and Apply take them as they take the
// whole frame's.

/// Where one of Claude's changes applies.
public enum ChangeTarget: Hashable, Sendable {
    /// A whole-frame slider (`EditControls.all`).
    case whole
    /// A layer already in the edit, by its id (`list_masks`).
    case layer(UUID)
    /// A found region's plain layer (`EditSettings.layerIndex`), added when the edit has none.
    case region(MaskRegion)
    /// Portrait's All: everyone who hasn't a value of their own.
    case portraitAll
    /// One person: the strip's number (`PortraitFace.index + 1`) and the face it stood for when
    /// Claude asked, so the change keeps to that face if the strip's order shifts.
    case person(number: Int, face: FaceKey)

    /// The person's face, if it's one person's.
    public var face: FaceKey? {
        if case .person(_, let face) = self { return face }
        return nil
    }
}

/// One card in Claude's proposal: what the owner checks or leaves out as one. Whole-frame changes
/// go by their section; the rest by their target.
public enum ProposalCard: Hashable, Sendable {
    case section(EditSettings.Group)
    case layer(UUID)
    case region(MaskRegion)
    case portraitAll
    case person(number: Int, face: FaceKey)

    public enum Group: Int, Comparable, Sendable, CaseIterable {
        case whole, masks, people

        public var title: String {
            switch self {
            case .whole: return "Whole Picture"
            case .masks: return "Masks"
            case .people: return "People"
            }
        }

        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    public var group: Group {
        switch self {
        case .section: return .whole
        case .layer, .region: return .masks
        case .portraitAll, .person: return .people
        }
    }

    /// Its title over its rows: the section's, the mask's, "All" or "Person 3".
    public func title(in settings: EditSettings) -> String {
        switch self {
        case .section(let g): return g.title
        case .layer(let id): return settings.layers.first { $0.id == id }?.title ?? "Mask"
        case .region(let r): return r.title
        case .portraitAll: return "All"
        case .person(let n, _): return "Person \(n)"
        }
    }

    /// How Claude reads it back (left out of a proposal): "Light", "Sky", "Person 3".
    public func name(in settings: EditSettings) -> String { title(in: settings) }
}

/// One change Claude asked for: a slider (made for its target), the value, and where it applies.
public struct TargetedChange: Sendable {
    public let target: ChangeTarget
    public let control: EditControl
    public let value: Double
    /// The Portrait slider, for a person's change: whether they have their own value of it.
    public let portrait: PortraitControl?

    public init(target: ChangeTarget, control: EditControl, value: Double, portrait: PortraitControl? = nil) {
        (self.target, self.control, self.value, self.portrait) = (target, control, value, portrait)
    }

    public var card: ProposalCard {
        switch target {
        case .whole: return .section(control.section)
        case .layer(let id): return .layer(id)
        case .region(let r): return .region(r)
        case .portraitAll: return .portraitAll
        case .person(let n, let face): return .person(number: n, face: face)
        }
    }

    /// "Exposure", "Sky · Highlights", "Person 3 · Exposure", "All · Smooth Skin".
    public func label(in settings: EditSettings) -> String {
        target == .whole ? control.name : "\(card.title(in: settings)) · \(control.name)"
    }
}

/// Claude's changes as one plan: made in a fixed order, the whole frame's, the masks' and All's
/// first, then each person's, so a person's value is set against All's final value; one equal to
/// it isn't kept as theirs (`EditSettings.setValue` clears it), and a change that ends where it
/// started is dropped. Cards left out (`excluding`) are made as if they weren't asked.
public struct ClaudePlan: Sendable {
    public let changes: [TargetedChange]

    public init(_ changes: [TargetedChange]) { self.changes = changes }

    /// One change as made: its card, the slider's from → to (and what was asked), and for a
    /// person, whether the value was theirs before and after; for a mask, whether it adds it.
    public struct Row: Sendable {
        public let card: ProposalCard
        public let change: EditControls.Change
        public let ownBefore: Bool
        public let ownAfter: Bool
        public let addsMask: Bool

        /// A person's own value the plan set back to All's: it follows All now.
        public var followsAll: Bool { ownBefore && !ownAfter }
        /// A person's value of their own after the plan.
        public var isOwn: Bool { ownAfter }
    }

    /// `settings` with the plan made, but for the cards in `excluding`, and the rows made.
    public func apply(to settings: EditSettings, excluding: Set<ProposalCard> = []) -> (settings: EditSettings, rows: [Row]) {
        var s = settings
        let taken = changes.filter { !excluding.contains($0.card) }
        let ordered = taken.filter { $0.target.face == nil } + taken.filter { $0.target.face != nil }
        var rows: [Row] = []
        for c in ordered {
            func own() -> Bool {
                guard let face = c.target.face, let p = c.portrait else { return false }
                return s.person(face)?.values[p] != nil
            }
            let ownBefore = own()
            let addsMask: Bool = {
                if case .region(let r) = c.target { return s.layerIndex(r) == nil }
                return false
            }()
            let from = c.control.get(s), to = c.value.clamped(to: c.control.range)
            c.control.set(&s, to)
            let ownAfter = own()
            // Its value as the edit now reads it (a person set to All's reads All's).
            let made = EditControls.Change(control: c.control, from: from, to: c.control.get(s), asked: c.value)
            guard abs(made.to - made.from) > 1e-9 || ownBefore != ownAfter else { continue }
            rows.append(Row(card: c.card, change: made, ownBefore: ownBefore, ownAfter: ownAfter,
                            addsMask: addsMask && s.layerIndex(regionOf(c.target)!) != nil))
        }
        return (s, rows)
    }

    private func regionOf(_ t: ChangeTarget) -> MaskRegion? {
        if case .region(let r) = t { return r }
        return nil
    }

    /// Every card's rows, for the panel: a checked card's as the plan makes them now; a card left
    /// out, as they'd be if it were put back (the rest as they are). In `cards`' order.
    public func rows(on settings: EditSettings, excluding: Set<ProposalCard> = []) -> [Row] {
        var rows = apply(to: settings, excluding: excluding).rows
        for card in cards where excluding.contains(card) {
            rows += apply(to: settings, excluding: excluding.subtracting([card])).rows.filter { $0.card == card }
        }
        let order = Dictionary(uniqueKeysWithValues: cards.enumerated().map { ($1, $0) })
        return rows.enumerated().sorted { a, b in
            let (x, y) = (order[a.element.card] ?? .max, order[b.element.card] ?? .max)
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
    }

    /// The cards, in the panel's order: the whole frame's by section, the masks as asked, All,
    /// then each person by number.
    public var cards: [ProposalCard] {
        var seen = Set<ProposalCard>(), out: [ProposalCard] = []
        for c in changes.map(\.card) where seen.insert(c).inserted { out.append(c) }
        func rank(_ c: ProposalCard) -> (Int, Int) {
            switch c {
            case .section(let g): return (0, EditControls.sectionOrder.firstIndex(of: g) ?? 99)
            case .layer, .region: return (1, 0)
            case .portraitAll: return (2, 0)
            case .person(let n, _): return (3, n)
            }
        }
        return out.enumerated().sorted { a, b in
            let (x, y) = (rank(a.element), rank(b.element))
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
    }

    /// The changes, each target and slider once: a later one replaces an earlier, where it was.
    public static func deduplicated(_ changes: [TargetedChange]) -> [TargetedChange] {
        var out: [TargetedChange] = [], at: [String: Int] = [:]
        for c in changes {
            let key = "\(c.target)|\(c.control.name.lowercased())"
            if let i = at[key] { out[i] = c } else {
                at[key] = out.count
                out.append(c)
            }
        }
        return out
    }
}

// MARK: Controls for a mask and for Portrait

extension EditControls {
    /// A mask's slider on the layer `id` (of `region`, whose range and behaviour it takes).
    public static func mask(_ slider: MaskSlider, layer id: UUID, region: MaskRegion) -> EditControl {
        EditControl(slider.title, .regions, range: slider.range(in: region), readout: maskReadout(slider), track: slider.track,
                    maskHelp(slider), defaultValue: { _ in 0 },
                    get: { s in s.layers.first { $0.id == id }?.adjustments[keyPath: slider.keyPath] ?? 0 },
                    set: { s, v in
                        guard let i = s.layers.firstIndex(where: { $0.id == id }) else { return }
                        s.layers[i].adjustments[keyPath: slider.keyPath] = v
                    })
    }

    /// A mask's slider on the region's plain layer, added by setting it when there's none
    /// (`EditSettings[region]`).
    public static func mask(_ slider: MaskSlider, region: MaskRegion) -> EditControl {
        EditControl(slider.title, .regions, range: slider.range(in: region), readout: maskReadout(slider), track: slider.track,
                    maskHelp(slider), defaultValue: { _ in 0 },
                    get: { $0[region][keyPath: slider.keyPath] },
                    set: { s, v in s[region][keyPath: slider.keyPath] = v })
    }

    private static func maskReadout(_ slider: MaskSlider) -> EditControl.Readout {
        slider == .exposure ? .value(decimals: 2, unit: "EV") : .hundredths
    }

    private static func maskHelp(_ slider: MaskSlider) -> String {
        switch slider {
        case .exposure: return "Brightness inside the mask, in stops"
        case .highlights: return "The mask's bright end pulled down (negative) or lifted"
        case .shadows: return "The mask's dark end lifted (positive) or deepened"
        case .contrast: return "Contrast inside the mask"
        case .dehaze: return "Haze removed (positive) or added inside the mask"
        case .clarity: return "Local contrast inside the mask"
        case .texture: return "Fine detail inside the mask brought out (positive) or softened"
        case .sharpening: return "Edges inside the mask crisper (positive) or softer"
        case .saturation: return "Colours inside the mask more or less colourful"
        case .temperature: return "The mask's own white balance: positive warmer, from the edit's"
        case .tint: return "The mask's own tint: negative greener, positive more magenta"
        case .lensBlur: return "Lens Blur added inside the mask (to the Detail tool's)"
        case .uniformity: return "Skin's colour evened toward its average"
        }
    }

    /// The mask's sliders Claude may set: its region's (`MaskRegion.sliders`).
    public static func maskSliders(_ region: MaskRegion) -> [MaskSlider] { region.sliders }

    /// A Portrait slider's name for Claude: Person's Exposure…, Skin's Shine, Uniformity, Skin
    /// Temperature…, Face Enhance's whole names ("Smooth Skin", "Eye Whites").
    public static func portraitName(_ c: PortraitControl) -> String {
        if let title = c.faceTitle { return title }
        switch c {
        case .skinHighlights: return "Shine"
        case .skinUniformity: return "Uniformity"
        case .skinTemperature: return "Skin Temperature"
        case .skinTint: return "Skin Tint"
        case .skinSaturation: return "Skin Saturation"
        default: return c.layer?.slider.title ?? c.rawValue
        }
    }

    /// The Portrait slider called `name` (case ignored).
    public static func portraitControl(named name: String) -> PortraitControl? {
        PortraitControl.allCases.first { portraitName($0).caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Every Portrait slider's name, for refusing a wrong one before the photo is read.
    public static let portraitNames: Set<String> = Set(PortraitControl.allCases.map { portraitName($0).lowercased() })

    /// A Portrait slider, All's (`person` nil) or one person's: their value, else All's; set, theirs
    /// (none when it's All's: `EditSettings.setValue`).
    public static func portrait(_ c: PortraitControl, person: FaceKey?) -> EditControl {
        let help: String = {
            if let face = faceHelp[c] { return face }
            switch c.layer?.region {
            case .person?: return "The person's light (Portrait's Person)"
            case .skin?: return "The skin's (Portrait's Skin)"
            default: return ""
            }
        }()
        return EditControl(portraitName(c), .faces, range: c.range,
                           readout: c == .personExposure ? .value(decimals: 2, unit: "EV") : .hundredths,
                           track: c.layer?.slider.track ?? .plain, help, defaultValue: { _ in 0 },
                           get: { $0.value(c, person: person) }, set: { $0.setValue(c, $1, person: person) })
    }
}

// MARK: What Claude reads: masks and people

public enum ClaudeMasks {
    /// The edit's layers in render order (id, title, what they're made of, each slider's value and
    /// range), then the regions found in the photo with no plain layer yet, with their coverage:
    /// a change naming one adds it.
    public static func describe(_ settings: EditSettings, masks: EditMasks?) -> JSONValue {
        let layers: [JSONValue] = settings.layers.map { layer -> JSONValue in
            let made = layer.selections.enumerated().map { i, sel in i == 0 ? sel.title : "\(sel.mode.sign) \(sel.title)" }
            var o: [String: JSONValue] = [
                "id": .string(layer.id.uuidString),
                "title": .string(layer.title),
                "madeOf": .string(made.joined(separator: " ")),
                "drawn": .bool(layer.hasDrawnParts),
            ]
            if layer.region.isPeople {
                o["portrait"] = "Portrait's Person or Skin: set these with person \"all\" or a person's number, not as a mask"
            } else {
                o["sliders"] = .array(EditControls.maskSliders(layer.region).map { slider -> JSONValue in
                    let c = EditControls.mask(slider, layer: layer.id, region: layer.region)
                    var s: [String: JSONValue] = ["name": .string(c.name), "value": .rounded(c.get(settings)),
                                                  "min": .rounded(c.range.lowerBound), "max": .rounded(c.range.upperBound)]
                    if let unit = c.unit { s["unit"] = .string(unit) }
                    return .object(s)
                })
            }
            return .object(o)
        }
        let found: [JSONValue] = (masks.map { m in
            MaskRegion.toolOrder.filter { r in !r.isPeople && m.has(r) && settings.layerIndex(r) == nil }
        } ?? []).map { r -> JSONValue in
            var o: [String: JSONValue] = ["region": .string(r.title)]
            if let c = masks?.coverage(r) { o["coveragePercent"] = .rounded(c * 100, 1) }
            return .object(o)
        }
        return [
            "layers": .array(layers),
            "foundWithoutLayer": .array(found),
            "note": "Name a layer by its id, or a found region by its name (\"Sky\") to use its plain layer, added if there's none. Masks are only adjusted: not drawn, reshaped or inverted.",
        ]
    }

    /// The region called `name` that a change may add or adjust as a mask: a found one, not
    /// Portrait's Person or Skin.
    public static func region(named name: String) -> MaskRegion? {
        MaskRegion.found.first { !$0.isPeople && ($0.title.caseInsensitiveCompare(name) == .orderedSame
                                                  || $0.rawValue.caseInsensitiveCompare(name) == .orderedSame) }
    }
}

public enum ClaudePeople {
    public static let note = "Each person's Portrait sliders follow All's unless that person has their own value. A value set equal to All's isn't kept as theirs: they follow All again. Name a person by their number (render with label_people shows each number beside the face)."

    /// The faces in the strip, by number, each with its region (for render) and its own values;
    /// with `values`, every Portrait slider's All value too.
    public static func describe(_ settings: EditSettings, faces: [PortraitFace], values: Bool) -> JSONValue {
        let people: [JSONValue] = faces.map { f -> JSONValue in
            let own = settings.person(f.key)?.values ?? [:]
            var o: [String: JSONValue] = [
                "number": .int(f.index + 1),
                "region": ["x": .rounded(f.square.minX), "y": .rounded(f.square.minY),
                           "width": .rounded(f.square.width), "height": .rounded(f.square.height)],
                "hasOwnValues": .bool(!own.isEmpty),
            ]
            if !own.isEmpty {
                o["ownValues"] = .object(Dictionary(uniqueKeysWithValues: own.map { (EditControls.portraitName($0.key), JSONValue.rounded($0.value)) }))
            }
            return .object(o)
        }
        var out: [String: JSONValue] = ["people": .array(people), "note": .string(note)]
        if values {
            out["all"] = .array(PortraitControl.allCases.map { c -> JSONValue in
                [
                    "name": .string(EditControls.portraitName(c)), "value": .rounded(settings.allValue(c)),
                    "min": .rounded(c.range.lowerBound), "max": .rounded(c.range.upperBound),
                ]
            })
        }
        return .object(out)
    }
}

// MARK: Numbers on Claude's picture

extension MCPImages {
    /// `image`, a render of `region` of the finished picture (nil: all of it), with each person's
    /// number in a small tag at the top right of their face's square (`PortraitFace.square`):
    /// Claude's copy only (`render`'s label_people), never the owner's view.
    public static func labelled(_ image: CGImage, people: [(number: Int, square: CGRect)], region: CGRect?) -> CGImage {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard !people.isEmpty,
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let r = region ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let size = max(14, max(w, h) * 0.022)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let picture = CGRect(x: 0, y: 0, width: w, height: h)
        for p in people {
            // The face's square in the image, top-left origin.
            let square = CGRect(x: (p.square.minX - r.minX) / r.width * w, y: (p.square.minY - r.minY) / r.height * h,
                                width: p.square.width / r.width * w, height: p.square.height / r.height * h)
            guard square.intersects(picture) else { continue }
            let text = NSAttributedString(string: "\(p.number)", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(text)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let pad = size * 0.3, tagWidth = bounds.width + pad * 2, tagHeight = size + pad
            let left = min(max(square.maxX - tagWidth * 0.5, 0), w - tagWidth)
            let top = min(max(square.minY - tagHeight * 0.3, 0), h - tagHeight)
            // Core Graphics' origin is at the bottom left.
            let tag = CGRect(x: left, y: h - top - tagHeight, width: tagWidth, height: tagHeight)
            let path = CGPath(roundedRect: tag, cornerWidth: pad, cornerHeight: pad, transform: nil)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
            ctx.setLineWidth(max(1, size * 0.07))
            ctx.addPath(path)
            ctx.strokePath()
            ctx.textPosition = CGPoint(x: tag.minX + pad - bounds.minX, y: tag.minY + (tagHeight - bounds.height) / 2 - bounds.minY)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage() ?? image
    }
}
