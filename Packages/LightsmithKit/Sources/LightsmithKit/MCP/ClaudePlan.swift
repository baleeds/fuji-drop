import CoreGraphics
import CoreText
import Foundation

// Claude's changes beyond the whole-frame sliders (docs/CLAUDE-TOOLS-PLAN.md): a mask's sliders
// and Portrait's, All's or one person's. Each is made an `EditControl` on the fly, addressing one
// layer or one person, so preview, proposal, the panel and Apply take them as they take the
// whole frame's.

/// Where one of Claude's changes applies, and the card in the proposal the owner checks or leaves
/// out as one: whole-frame changes by their section, the rest by their mask or person.
public enum ProposalCard: Hashable, Sendable {
    case section(EditSettings.Group)
    /// The film stock chosen (with what it starts: its grain, halation, Intensity).
    case stock
    /// The crop.
    case crop
    /// A layer already in the edit, by its id (`list_masks`).
    case layer(UUID)
    /// A found region's plain layer (`EditSettings.layerIndex`), added when the edit has none.
    case region(MaskRegion)
    /// Portrait's All: everyone who hasn't a value of their own.
    case portraitAll
    /// One person: the strip's number (`PortraitFace.number`) and the face it stood for when
    /// Claude asked, so the change keeps to that face if the strip's order shifts.
    case person(number: Int, face: FaceKey)

    /// The panel's groups, in its order.
    public enum Group: CaseIterable, Sendable {
        case whole, masks, people

        public var title: String {
            switch self {
            case .whole: return "Whole Picture"
            case .masks: return "Masks"
            case .people: return "People"
            }
        }
    }

    public var group: Group {
        switch self {
        case .section, .stock, .crop: return .whole
        case .layer, .region: return .masks
        case .portraitAll, .person: return .people
        }
    }

    /// The person's face, if it's one person's.
    public var face: FaceKey? {
        if case .person(_, let face) = self { return face }
        return nil
    }

    /// Its title over its rows, and how Claude reads it back: the section's, the mask's, "All" or
    /// "Person 3".
    public func title(in settings: EditSettings) -> String {
        switch self {
        case .section(let g): return g.title
        case .stock: return "Film Stock"
        case .crop: return "Crop"
        case .layer(let id): return settings.layerIndex(id: id).map { settings.layers[$0].title } ?? "Mask"
        case .region(let r): return r.title
        case .portraitAll: return "All"
        case .person(let n, _): return "Person \(n)"
        }
    }
}

/// One change Claude asked for: a slider (made for its card), the value, and where it applies.
public struct TargetedChange: Sendable {
    public let card: ProposalCard
    public let control: EditControl
    public let value: Double
    /// The Portrait slider, for a person's change: whether they have their own value of it.
    public let portrait: PortraitControl?

    public init(_ card: ProposalCard, control: EditControl, value: Double, portrait: PortraitControl? = nil) {
        (self.card, self.control, self.value, self.portrait) = (card, control, value, portrait)
    }
}

/// Claude's changes as one plan: made in a fixed order, the whole frame's, the masks' and All's
/// first, then each person's, so a person's value is set against All's final value; one equal to
/// it isn't kept as theirs (`EditSettings.setValue` clears it), and a change that ends where it
/// started is dropped. Cards left out (`excluding`) are made as if they weren't asked.
public struct ClaudePlan: Sendable {
    public let changes: [TargetedChange]
    /// The stock chosen, made before the sliders (so Stock Intensity, Grain and Halation asked
    /// for are set on it).
    public let stock: StockChoice?
    /// The crop, as the finished picture's orientation has it (`EditSettings.shownCrop`).
    public let crop: EditSettings.Crop?
    /// The picture's size before the crop, as it's turned (`EditSettings.orientedSize`): for the
    /// crop's sizes in pixels.
    public let pictureSize: CGSize?

    /// Each card and slider once: a later change replaces an earlier, where it was.
    public init(_ changes: [TargetedChange], stock: StockChoice? = nil, crop: EditSettings.Crop? = nil, pictureSize: CGSize? = nil) {
        (self.stock, self.crop, self.pictureSize) = (stock, crop, pictureSize)
        var out: [TargetedChange] = [], at: [String: Int] = [:]
        for c in changes {
            let key = "\(c.card)|\(c.control.name.lowercased())"
            if let i = at[key] { out[i] = c } else {
                at[key] = out.count
                out.append(c)
            }
        }
        self.changes = out
    }

    /// One change as made: its card, the slider's from → to (and what was asked); for a person,
    /// whether the value is theirs after it, or was and now follows All; for a mask, whether it
    /// adds it.
    public struct Row: Sendable {
        public let card: ProposalCard
        public let value: Value
        public let isOwn: Bool
        public let followsAll: Bool
        public let addsMask: Bool

        /// A slider's from → to, or the stock's or the crop's in words (Classic → Portra 400).
        public enum Value: Sendable {
            case slider(EditControls.Change)
            case choice(from: String, to: String)
        }

        init(card: ProposalCard, _ value: Value, isOwn: Bool = false, followsAll: Bool = false, addsMask: Bool = false) {
            (self.card, self.value, self.isOwn, self.followsAll, self.addsMask) = (card, value, isOwn, followsAll, addsMask)
        }

        /// The slider's change; nil for the stock's or the crop's own row.
        public var change: EditControls.Change? {
            if case .slider(let c) = value { return c }
            return nil
        }

        /// A slider the stock moved (its own Intensity, grain or halation), not one asked for.
        public var withStock: Bool { card == .stock && change != nil }

        /// "Exposure", "Sky · Highlights", "Person 3 · Exposure", "Film Stock", "Film Stock · Grain".
        public func label(in settings: EditSettings) -> String {
            guard let change else { return card.title(in: settings) }
            if case .section = card { return change.name }
            return "\(card.title(in: settings)) · \(change.name)"
        }
    }

    /// `settings` with the plan made, but for the cards in `excluding`, and the rows made.
    public func apply(to settings: EditSettings, excluding: Set<ProposalCard> = []) -> (settings: EditSettings, rows: [Row]) {
        var s = settings
        let taken = changes.filter { !excluding.contains($0.card) }
        var rows: [Row] = []
        if let stock, !excluding.contains(.stock), StockChoice(s) != stock {
            let before = s
            s = stock.applied(to: s)
            rows.append(Row(card: .stock, .choice(from: StockChoice(before).name ?? before.stock, to: stock.name ?? stock.id)))
            // What the stock starts: its Intensity, grain and halation.
            for c in EditControls.wholeFrame {
                let from = c.get(before), to = c.get(s)
                guard abs(to - from) > 1e-9 else { continue }
                rows.append(Row(card: .stock, .slider(EditControls.Change(control: c, from: from, to: to, asked: to))))
            }
        }
        if let crop, !excluding.contains(.crop), !ClaudeCrop.same(s.shownCrop, crop) {
            let from = s.shownCrop
            s.shownCrop = crop
            rows.append(Row(card: .crop, .choice(from: ClaudeCrop.describe(from, pictureSize: pictureSize),
                                                 to: ClaudeCrop.describe(crop, pictureSize: pictureSize))))
        }
        for c in taken.filter({ $0.card.face == nil }) + taken.filter({ $0.card.face != nil }) {
            func own() -> Bool {
                guard let face = c.card.face, let p = c.portrait else { return false }
                return s.person(face)?.values[p] != nil
            }
            let ownBefore = own()
            var addsMask = false
            if case .region(let r) = c.card { addsMask = s.layerIndex(r) == nil }
            let (next, made) = EditControls.apply([(c.control, c.value)], to: s)
            s = next
            let ownAfter = own()
            // Its value as the edit now reads it (a person set to All's reads All's).
            let change = EditControls.Change(control: c.control, from: made[0].from, to: c.control.get(s), asked: c.value)
            // Kept only when it changed something: so a mask counts as added only when it was.
            guard abs(change.to - change.from) > 1e-9 || ownBefore != ownAfter else { continue }
            rows.append(Row(card: c.card, .slider(change), isOwn: ownAfter, followsAll: ownBefore && !ownAfter, addsMask: addsMask))
        }
        return (s, rows)
    }

    /// Every card's rows, for the panel, in `cards`' order: a checked card's as the plan makes them
    /// now; a card left out, as they'd be if it were put back (the rest as they are).
    public func rows(on settings: EditSettings, excluding: Set<ProposalCard> = []) -> [Row] {
        var rows = apply(to: settings, excluding: excluding).rows
        for card in cards where excluding.contains(card) {
            rows += apply(to: settings, excluding: excluding.subtracting([card])).rows.filter { $0.card == card }
        }
        let byCard = Dictionary(grouping: rows, by: \.card)
        return cards.flatMap { byCard[$0] ?? [] }
    }

    /// The cards, in the panel's order: by group; the whole frame's by section, the masks as
    /// asked, All, then each person by number.
    public var cards: [ProposalCard] {
        var seen = Set<ProposalCard>(), out: [ProposalCard] = []
        let asked = (stock != nil ? [ProposalCard.stock] : []) + changes.map(\.card) + (crop != nil ? [ProposalCard.crop] : [])
        for c in asked where seen.insert(c).inserted { out.append(c) }
        func rank(_ c: ProposalCard) -> (Int, Int) {
            let within: Int
            switch c {
            case .stock: within = -1
            case .crop: within = .max
            case .section(let g): within = EditControls.sectionOrder.firstIndex(of: g) ?? .max
            case .layer, .region, .portraitAll: within = 0
            case .person(let n, _): within = n
            }
            return (ProposalCard.Group.allCases.firstIndex(of: c.group) ?? 0, within)
        }
        return out.enumerated().sorted { a, b in
            let (x, y) = (rank(a.element), rank(b.element))
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
    }
}

// MARK: Changes as Claude asks them

/// One change as Claude asked it: a slider's name and value, and where (`mask`, `person`).
public struct AskedChange: Sendable {
    public enum Person: Hashable, Sendable {
        case all, number(Int)

        /// A tool's `person`: a number from list_people, or "all"; nil when it's not given.
        public static func parse(_ value: JSONValue?) throws -> Person? {
            guard let value, value != .null else { return nil }
            if let word = value.string, word.caseInsensitiveCompare("all") == .orderedSame { return .all }
            guard let n = value.double ?? value.string.flatMap({ Double($0) }), n >= 1, n <= 10_000, n == n.rounded() else {
                throw MCPToolError("person is a number from list_people, or \"all\"")
            }
            return .number(Int(n))
        }
    }
    public let name: String
    /// The value to set it to, or with `relative`, the amount to add to its value as it is.
    public let value: Double
    public let relative: Bool
    public let mask: String?
    public let person: Person?

    public init(name: String, value: Double, relative: Bool = false, mask: String? = nil, person: Person? = nil) {
        (self.name, self.value, self.relative, self.mask, self.person) = (name, value, relative, mask, person)
    }
}

extension ClaudePlan {
    /// A tool's `changes` as asked. Unknown names, and a mask and a person together, are refused
    /// here, before the owner is asked: a mistake shouldn't put a question over their photo. Where
    /// each applies (a layer, a region, a face) is resolved once the photo is read (`resolve`).
    public static func parse(_ args: JSONValue) throws -> [AskedChange] {
        guard let value = args["changes"], value != .null else { return [] }
        guard case .array(let items) = value else { throw MCPToolError("changes is a list of {name, value or by}") }
        return try items.map { item -> AskedChange in
            guard let name = item["name"]?.string else { throw MCPToolError("Each change needs a slider's name") }
            let set = item["value"]?.double, by = item["by"]?.double
            guard (set == nil) != (by == nil) else {
                throw MCPToolError("\(name): give value (the value to set) or by (the amount to add), as a number, not both")
            }
            let value = set ?? by!, relative = by != nil
            let mask = item["mask"]?.string
            let person = try AskedChange.Person.parse(item["person"])
            if mask != nil, person != nil { throw MCPToolError("A change has a mask or a person, not both (\(name))") }
            if person != nil {
                guard EditControls.portraitControl(named: name) != nil else {
                    throw MCPToolError("Not a Portrait slider: \(name). With person, use one of: \(PortraitControl.allCases.map(EditControls.portraitName).joined(separator: ", ")).")
                }
            } else if mask != nil {
                guard EditControls.maskSlider(named: name) != nil else {
                    throw MCPToolError("Not a mask's slider: \(name). Masks' sliders are: \(MaskSlider.allCases.map(\.title).joined(separator: ", ")).")
                }
            } else if !EditControls.names.contains(name.lowercased()) {
                throw MCPToolError("Not a slider: \(name). Use names from list_controls (or set mask or person for a mask's or a person's).")
            }
            return AskedChange(name: name, value: value, relative: relative, mask: mask, person: person)
        }
    }

    /// The asked changes made controls on the photo read: a whole-frame slider (Face Enhance's as
    /// All's, which they are), a mask's (a layer by id, or a found region's, added if there's
    /// none), or a Portrait slider for All or a person (their number in the strip); with the stock
    /// and the crop asked (`stocks`: the choices this Mac has). `masks`: the photo's, nil while
    /// `masksFinding` (or when they couldn't be found); `faces`: the strip's.
    ///
    /// A change that would do nothing on this photo is refused, never shown as made: a mask or a
    /// person while the masks are being found, a person no one could be told apart from.
    public static func resolve(_ asked: [AskedChange], stock: String? = nil, crop: AskedCrop? = nil, stocks: [StockChoice] = [],
                               settings: EditSettings, masks: EditMasks?, masksFinding: Bool,
                               faces: [PortraitFace], source: EditRenderer.Source?) throws -> ClaudePlan {
        let stillFinding = "The photo's masks are still being found: a change to a mask or a person would show nothing yet. Try again in a moment."
        func needMasks() throws -> EditMasks {
            guard let masks else {
                throw MCPToolError(masksFinding ? stillFinding
                    : "This photo's masks couldn't be found, so no mask or person can be adjusted on it.")
            }
            return masks
        }
        func portrait(_ c: PortraitControl, _ person: AskedChange.Person, _ a: AskedChange) throws -> TargetedChange {
            let masks = try needMasks()
            guard case .number(let n) = person else {
                // Face Enhance's work on the faces' parts; Person's and Skin's on the people.
                guard c.faceTitle != nil ? masks.faces?.faces.isEmpty == false : masks.has(.person) else {
                    throw MCPToolError(c.faceTitle != nil
                        ? "No faces were found in this photo, so \(EditControls.portraitName(c)) would change nothing."
                        : "No people were found in this photo, so \(EditControls.portraitName(c)) would change nothing.")
                }
                let control = EditControls.portrait(c, person: nil)
                return TargetedChange(.portraitAll, control: control, value: value(a, control), portrait: c)
            }
            let face = try ClaudePeople.face(n, in: faces, masksFinding: masksFinding)
            // A person's own values render only in their share of the people (`PortraitPasses`).
            guard masks.peopleSplit != nil else {
                throw MCPToolError("Person \(n) can't be adjusted on their own on this photo: Lightsmith couldn't tell its people apart. Use person \"all\", or a mask.")
            }
            let control = EditControls.portrait(c, person: face.key)
            return TargetedChange(.person(number: n, face: face.key), control: control, value: value(a, control), portrait: c)
        }
        // The stock is made before the sliders (`apply`): `by` adds to its values (its own
        // Intensity, grain and halation), not the ones it replaces.
        let chosen = try stock.map { try ClaudeStocks.choice(named: $0, among: stocks) }
        let base = chosen.map { $0.applied(to: settings) } ?? settings
        /// The value asked, or with `by`, the slider's value then plus it.
        func value(_ a: AskedChange, _ control: EditControl) -> Double {
            a.relative ? control.get(base) + a.value : a.value
        }
        let made = try asked.map { a -> TargetedChange in
            if let p = a.person {
                guard let c = EditControls.portraitControl(named: a.name) else { throw MCPToolError("Not a Portrait slider: \(a.name)") }
                return try portrait(c, p, a)
            }
            if let m = a.mask {
                guard let slider = EditControls.maskSlider(named: a.name) else { throw MCPToolError("Not a mask's slider: \(a.name)") }
                func checked(_ region: MaskRegion, _ title: String) throws -> MaskRegion {
                    guard region.sliders.contains(slider) else {
                        throw MCPToolError("\(title) has no \(slider.title) slider. Its sliders are: \(region.sliders.map(\.title).joined(separator: ", ")).")
                    }
                    return region
                }
                func onLayer(_ id: UUID, _ region: MaskRegion) -> TargetedChange {
                    let control = EditControls.mask(slider, region: region, layer: id)
                    return TargetedChange(.layer(id), control: control, value: value(a, control))
                }
                if let id = UUID(uuidString: m), let i = settings.layerIndex(id: id) {
                    let layer = settings.layers[i]
                    guard !layer.region.isPeople else {
                        throw MCPToolError("\(layer.title) is Portrait's: set it with person \"all\" or a person's number.")
                    }
                    let region = try checked(layer.region, layer.title)
                    // A mask only drawn renders without the found ones; any other needs them.
                    if !layer.selections.allSatisfy(\.isDrawn) { _ = try needMasks() }
                    return onLayer(id, region)
                }
                guard let named = ClaudeMasks.region(named: m) else {
                    throw MCPToolError("Not a mask: \(m). Use a layer's id or a found region's name from list_masks.")
                }
                let region = try checked(named, named.title)
                let masks = try needMasks()
                if let i = settings.layerIndex(region) { return onLayer(settings.layers[i].id, region) }
                guard masks.has(region) else {
                    throw MCPToolError("\(region.title) wasn't found in this photo: list_masks lists the regions found.")
                }
                let control = EditControls.mask(slider, region: region)
                return TargetedChange(.region(region), control: control, value: value(a, control))
            }
            guard let c = EditControls.named(a.name, source: source) else { throw MCPToolError("Not a slider: \(a.name)") }
            // Face Enhance's whole-frame sliders are All's: one card, one value.
            if c.section == .faces, let p = EditControls.portraitControl(named: a.name) { return try portrait(p, .all, a) }
            return TargetedChange(.section(c.section), control: c, value: value(a, c))
        }
        let size = source.map { settings.orientedSize($0.size) }
        let cropped = try crop.map { asked -> EditSettings.Crop in
            guard let size else { throw MCPToolError("The photo isn't read yet: try again in a moment.") }
            return try asked.crop(pictureSize: size)
        }
        return ClaudePlan(made, stock: chosen, crop: cropped, pictureSize: size)
    }
}

// MARK: Stock and crop

public enum ClaudeStocks {
    /// The choice called `name` among `stocks` (its name, or its id; case ignored).
    public static func choice(named name: String, among stocks: [StockChoice]) throws -> StockChoice {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        if let found = stocks.first(where: { ($0.name ?? "").caseInsensitiveCompare(wanted) == .orderedSame })
            ?? stocks.first(where: { $0.id.caseInsensitiveCompare(wanted) == .orderedSame }) {
            return found
        }
        throw MCPToolError("Not a film stock: \(name). list_stocks gives the stocks by name.")
    }

    /// The stocks Claude can choose, by name, each with what it is and whether it's the photo's.
    public static func describe(_ stocks: [StockChoice], settings: EditSettings) -> JSONValue {
        let current = StockChoice(settings)
        let listed: [JSONValue] = stocks.compactMap { choice in
            guard let name = choice.name else { return nil }
            var o: [String: JSONValue] = ["name": .string(name)]
            switch choice {
            case .stock(let id):
                if let d = StockLibrary.stock(id)?.header.description { o["description"] = .string(d) }
            case .refined:
                o["description"] = "A stock refined in Lightsmith's Refinery"
            case .custom:
                o["description"] = "A look imported as a table"
            }
            if choice == current { o["current"] = true }
            return .object(o)
        }
        return [
            "current": .string(current.name ?? settings.stock),
            "stocks": .array(listed),
            "note": "A stock starts its own Intensity (refined stocks at full), grain and halation, as choosing it in Lightsmith does; set Stock Intensity, Grain or Halation in the same changes to keep your own. The proposal lists every slider the stock moves.",
        ]
    }
}

/// A crop as Claude asks it (`crop` on preview_changes and propose_plan): none, or a rectangle
/// of the picture before any crop (as render with uncropped shows it), an aspect, or both.
public struct AskedCrop: Sendable, Equatable {
    /// Normalized, top-left origin, in the uncropped picture as it's turned. Nil: as large as the
    /// aspect allows, centred.
    public var rect: CGRect?
    /// Width / height in pixels; nil: free.
    public var aspect: Aspect?
    /// No crop: the whole picture.
    public var none = false

    public enum Aspect: Sendable, Equatable {
        case original, ratio(Double)
    }

    public static let aspects = ["original", "1:1", "4:5", "5:4", "2:3", "3:2", "3:4", "4:3", "9:16", "16:9", "5:7", "7:5"]

    /// A tool's `crop`: "none", or {x, y, width, height} and/or {aspect}. Nil when it's not given.
    public static func parse(_ value: JSONValue?) throws -> AskedCrop? {
        guard let value, value != .null else { return nil }
        if let word = value.string {
            guard ["none", "full"].contains(word.lowercased()) else { throw MCPToolError("crop is \"none\" or {x, y, width, height, aspect}") }
            return AskedCrop(none: true)
        }
        var out = AskedCrop()
        if let a = value["aspect"]?.string { out.aspect = try parseAspect(a) }
        if ["x", "y", "width", "height"].contains(where: { value[$0] != nil }) {
            out.rect = try MCPRegion.parse(value, name: "crop", minimum: 0.05)
        }
        guard out.rect != nil || out.aspect != nil else { throw MCPToolError("crop needs a rectangle, an aspect, or both (or \"none\")") }
        return out
    }

    /// "4:5" (width:height), "original".
    static func parseAspect(_ text: String) throws -> Aspect {
        let t = text.lowercased().trimmingCharacters(in: .whitespaces)
        if t == "original" { return .original }
        let parts = t.split(separator: ":").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, let w = parts[0], let h = parts[1], w > 0, h > 0, w / h > 0.1, w / h < 10 else {
            throw MCPToolError("aspect is width:height, such as \(aspects.joined(separator: ", "))")
        }
        return .ratio(w / h)
    }

    /// The crop made on a picture of `pictureSize` (pixels, as it's turned): the rectangle, made
    /// the aspect by trimming its longer way about its centre, kept inside the picture.
    public func crop(pictureSize size: CGSize) throws -> EditSettings.Crop {
        if none { return .full }
        guard size.width > 0, size.height > 0 else { throw MCPToolError("The photo's size isn't known yet: try again in a moment.") }
        var r = rect ?? PhotoEngine.wholePicture
        if let aspect {
            let pixels: Double = {
                switch aspect {
                case .original: return size.width / size.height
                case .ratio(let x): return x
                }
            }()
            // Width / height in normalized units.
            let n = pixels * size.height / size.width
            let (cx, cy) = (r.midX, r.midY)
            var (w, h) = (r.width, r.height)
            if w / h > n { w = h * n } else { h = w / n }
            r = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
        }
        let c = EditSettings.Crop(x: r.minX, y: r.minY, width: r.width, height: r.height)
        guard c.width >= 0.05, c.height >= 0.05 else { throw MCPToolError("That crop would be under 5 % of the picture on a side.") }
        return c.clamped
    }
}

/// A part of the picture as Claude's tools take it (`region`, `crop`): {x, y, width, height}, each
/// 0-1 from the top left, kept within the picture.
public enum MCPRegion {
    /// Nil when it's not given; refused when it's incomplete or smaller than `minimum` a side.
    public static func parse(_ value: JSONValue?, name: String, minimum: Double) throws -> CGRect? {
        guard let value, value != .null else { return nil }
        guard let x = value["x"]?.double, let y = value["y"]?.double, let w = value["width"]?.double, let h = value["height"]?.double
        else { throw MCPToolError("\(name) needs x, y, width and height, each 0-1") }
        let r = CGRect(x: x, y: y, width: w, height: h).intersection(PhotoEngine.wholePicture)
        guard !r.isNull, r.width >= minimum, r.height >= minimum else {
            throw MCPToolError("\(name) must lie within 0-1 and be at least \(minimum) wide and high")
        }
        return r
    }
}

public enum ClaudeCrop {
    /// Whether two crops are the same but for rounding (turning one to the finished picture and
    /// back isn't exact).
    public static func same(_ a: EditSettings.Crop, _ b: EditSettings.Crop) -> Bool {
        abs(a.x - b.x) < 1e-6 && abs(a.y - b.y) < 1e-6 && abs(a.width - b.width) < 1e-6 && abs(a.height - b.height) < 1e-6
    }

    /// "Whole picture, 6000×4000", "3200×4000 (4:5)": its size in pixels on `pictureSize`, and
    /// its aspect as paste's summary names it.
    public static func describe(_ crop: EditSettings.Crop, pictureSize: CGSize?) -> String {
        guard let size = pictureSize, size.width > 0, size.height > 0 else {
            return crop.isFull ? "Whole picture" : String(format: "%.0f%% × %.0f%%", crop.width * 100, crop.height * 100)
        }
        let w = (crop.width * size.width).rounded(), h = (crop.height * size.height).rounded()
        let px = "\(Int(w))×\(Int(h))"
        return crop.isFull ? "Whole picture, \(px)" : "\(px) (\(CopiedEdit.aspect(w / max(h, 1))))"
    }
}

extension PortraitFace {
    /// The person's number, as the strip names them ("Person 3") and Claude asks for them.
    public var number: Int { index + 1 }
}

// MARK: Controls for a mask and for Portrait

extension EditControls {
    /// A mask's slider: on the layer `id` (`EditSettings[layer:]`), or with none, on the region's
    /// plain layer (`EditSettings[region]`), added by setting it when there's none. `region`
    /// gives its range and behaviour.
    public static func mask(_ slider: MaskSlider, region: MaskRegion, layer id: UUID? = nil) -> EditControl {
        EditControl(slider.title, .regions, range: slider.range(in: region), readout: maskReadout(slider), track: slider.track,
                    maskHelp(slider), defaultValue: { _ in 0 },
                    get: { s in (id.map { s[layer: $0] } ?? s[region])[keyPath: slider.keyPath] },
                    set: { s, v in
                        if let id { s[layer: id][keyPath: slider.keyPath] = v } else { s[region][keyPath: slider.keyPath] = v }
                    })
    }

    /// The mask's slider called `name` (case ignored).
    public static func maskSlider(named name: String) -> MaskSlider? {
        MaskSlider.allCases.first { $0.title.caseInsensitiveCompare(name) == .orderedSame }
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
            // Which way it goes, as the mask's slider says it.
            guard let layer = c.layer else { return "" }
            switch layer.region {
            case .person: return "Portrait's Person, the whole person: " + maskHelp(layer.slider)
            case .skin: return "Portrait's Skin, only the skin: " + maskHelp(layer.slider)
            default: return maskHelp(layer.slider)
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
            var o: [String: JSONValue] = [
                "id": .string(layer.id.uuidString),
                "title": .string(layer.title),
                "madeOf": .string(layer.selectionSummary),
                "drawn": .bool(layer.hasDrawnParts),
            ]
            if layer.region.isPeople {
                o["portrait"] = "Portrait's Person or Skin: set these with person \"all\" or a person's number, not as a mask"
            } else {
                o["sliders"] = .array(layer.region.sliders.map { slider -> JSONValue in
                    let c = EditControls.mask(slider, region: layer.region, layer: layer.id)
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
    /// Person `number` (the strip's) of `faces`, or why there's none.
    public static func face(_ number: Int, in faces: [PortraitFace], masksFinding: Bool) throws -> PortraitFace {
        guard let face = faces.first(where: { $0.number == number }) else {
            throw MCPToolError(faces.isEmpty && masksFinding
                ? "The photo's people are still being found. Try again in a moment."
                : faces.isEmpty
                ? "No one on this photo can be adjusted on their own: use person \"all\"."
                : "No person \(number) on this photo. Its people are \(faces.map { String($0.number) }.joined(separator: ", ")) (list_people; render with label_people shows who is who).")
        }
        return face
    }

    public static let note = "Each person's Portrait sliders follow All's unless that person has their own value. A value set equal to All's isn't kept as theirs: they follow All again. Name a person by their number (render with label_people shows each number beside the face)."

    /// The faces in the strip, by number, each with its region (for render) and its own values;
    /// with `values`, every Portrait slider's All value too.
    public static func describe(_ settings: EditSettings, faces: [PortraitFace], values: Bool) -> JSONValue {
        let people: [JSONValue] = faces.map { f -> JSONValue in
            let own = settings.person(f.key)?.values ?? [:]
            var o: [String: JSONValue] = [
                "number": .int(f.number),
                "region": ["x": .rounded(f.square.minX), "y": .rounded(f.square.minY),
                           "width": .rounded(f.square.width), "height": .rounded(f.square.height)],
                "hasOwnValues": .bool(f.hasOverrides),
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
                    "help": .string(EditControls.portrait(c, person: nil).help),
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
