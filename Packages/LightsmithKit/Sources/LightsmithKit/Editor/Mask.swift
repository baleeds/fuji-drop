import CoreImage
import Foundation

/// One mask in an edit (docs/MASKS-PLAN.md M3, M5): its selections combined in order, a name,
/// and the adjustments inside it. An edit's layers render in order, each seeing the ones before it.
///
/// The first selection is the mask's own: its region gives the layer its behaviour (sliders, Show
/// Mask colour, tones), and it's stored as layers were before M5 (`mask` or, made by hand,
/// `gradient`, `brush` or `selected`;
/// `inverted`, `steps`), so a layer with one auto selection reads and saves as it did. Later
/// selections are added to it, subtracted from it or intersected with it (`MaskSelection.Mode`).
///
/// Portrait's Person and Skin are two layers kept side by side, the person and their skin
/// (`MaskRegion.person`, then `.skin`; the iPhone shows them as one item with Face Enhance until
/// it has Portrait). People in Masks is a layer like any other (`.people`). Background is the
/// Subject inverted.
public struct Mask: Codable, Equatable, Sendable, Identifiable {
    /// Its first selection's.
    public var id: UUID {
        get { selections[0].id }
        set { selections[0].id = newValue }
    }
    /// Never empty. The first is the mask's own (its id the layer's, its mode ignored).
    public internal(set) var selections: [MaskSelection]
    /// The user's name for it; nil shows the mask's own (`title`).
    public var name: String?
    public var adjustments: EditSettings.MaskAdjustments

    /// What the first selection is of: its auto mask's region (the Subject for the Background), or
    /// its gradient's kind, the brush, or a smart selection.
    public var kind: MaskRegion { selections[0].kind }
    /// Whether the first selection is inverted.
    public var inverted: Bool {
        get { selections[0].inverted }
        set { selections[0].inverted = newValue }
    }
    /// Whether the first selection is made by hand (a gradient, brush or smart selection, M5), not
    /// one of the photo's masks.
    public var isDrawn: Bool { selections[0].isDrawn }
    /// Whether any of its selections is made by hand (a gradient, brush or smart selection): its
    /// tone is blended in stops (`EditSettings.blendsInStops`).
    public var hasDrawnParts: Bool { selections.contains(where: \.isDrawn) }
    /// What's done to the first selection before its adjustments (docs/MASKS-PLAN.md M4b): Choke
    /// and Feather.
    public var steps: MaskSteps {
        get { selections[0].steps }
        set { selections[0].steps = newValue }
    }

    /// A layer of one selection, `first`, on its id.
    public init(_ first: MaskSelection, name: String? = nil, adjustments: EditSettings.MaskAdjustments = .init()) {
        selections = [first]
        (self.name, self.adjustments) = (name, adjustments)
    }

    public init(id: UUID = UUID(), mask: AutoMaskRef, name: String? = nil, inverted: Bool = false,
                adjustments: EditSettings.MaskAdjustments = .init()) {
        self.init(MaskSelection(id: id, source: .auto(mask), inverted: inverted), name: name, adjustments: adjustments)
    }

    /// A new mask on a gradient (M5), on a new id.
    public init(gradient: MaskGradient, adjustments: EditSettings.MaskAdjustments = .init()) {
        self.init(MaskSelection(source: .gradient(gradient)), adjustments: adjustments)
    }

    private enum CodingKeys: String, CodingKey { case id, mask, name, inverted, adjustments, steps, selections, gradient, brush, selected }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var first = MaskSelection(id: try c.decode(UUID.self, forKey: .id),
                                  source: try MaskSelection.Source(from: c, auto: .mask, gradient: .gradient, brush: .brush, selected: .selected),
                                  inverted: try c.decode(Bool.self, forKey: .inverted))
        // Layers from before version 18 have none.
        first.steps = try c.decodeIfPresent(MaskSteps.self, forKey: .steps) ?? MaskSteps()
        // Layers from before version 20 have only the first.
        selections = [first] + (try c.decodeIfPresent([MaskSelection].self, forKey: .selections) ?? [])
        name = try c.decodeIfPresent(String.self, forKey: .name)
        adjustments = try c.decode(EditSettings.MaskAdjustments.self, forKey: .adjustments)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try selections[0].source.encode(to: &c, auto: .mask, gradient: .gradient, brush: .brush, selected: .selected)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(inverted, forKey: .inverted)
        try c.encode(adjustments, forKey: .adjustments)
        // Left out when there are none, so the layer reads as before.
        if !steps.isIdentity { try c.encode(steps, forKey: .steps) }
        if selections.count > 1 { try c.encode(Array(selections.dropFirst()), forKey: .selections) }
    }

    /// A new layer on the region (`MaskSelection(region)`: Background is the Subject inverted, a
    /// gradient or brush a new one). Its id is the region's own (`regionID`), so an old edit decodes
    /// to the same layers every time, and Auto run twice makes equal edits; a drawn one's is new.
    public init(_ region: MaskRegion, adjustments: EditSettings.MaskAdjustments = .init()) {
        var first = MaskSelection(region)
        if !region.isDrawn { first.id = Self.regionID(region) }
        self.init(first, adjustments: adjustments)
    }

    /// The regions with a fixed id, in its order: the measured ones, then People (the mask), so
    /// theirs stay as they were. Only add at the end (`MaskRegion.found`).
    static let fixedIDOrder = MaskRegion.found

    /// The fixed id of a region's first layer.
    static func regionID(_ region: MaskRegion) -> UUID {
        let n = fixedIDOrder.firstIndex(of: region) ?? 0
        return UUID(uuidString: String(format: "6D61736B-0000-4000-8000-%012X", n + 1))!
    }

    /// The region whose behaviour it takes (its sliders, Show Mask colour, tones, Exposure
    /// range): its first selection's.
    public var region: MaskRegion { selections[0].region }

    /// Whether its first selection is inverted on top of what its region measures.
    public var invertsMask: Bool { selections[0].invertsMask }

    /// Whether it combines more than one selection.
    public var isCombined: Bool { selections.count > 1 }

    /// What it's made of, in a line (the Selection strips', Claude's `list_masks`): "Sky − Person".
    public var selectionSummary: String {
        selections.enumerated().map { i, s in i == 0 ? s.title : "\(s.mode.sign) \(s.title)" }.joined(separator: " ")
    }

    /// Its name, else its region's (an inverted mask other than the Subject says so).
    public var title: String {
        if let name, !name.isEmpty { return name }
        return selections[0].title
    }

    /// Whether it changes the picture.
    public var isActive: Bool { !adjustments.isIdentity }

    /// The index of its selection with `id`.
    public func selectionIndex(id: UUID) -> Int? { selections.firstIndex { $0.id == id } }

    /// Adds a selection on the region (`MaskSelection(region)`) after the rest. Returns its id.
    @discardableResult
    public mutating func addSelection(_ region: MaskRegion, mode: MaskSelection.Mode) -> UUID {
        addSelection(MaskSelection(region), mode: mode)
    }

    /// Adds `selection` after the rest, joined by `mode`. Returns its id.
    @discardableResult
    public mutating func addSelection(_ selection: MaskSelection, mode: MaskSelection.Mode) -> UUID {
        var selection = selection
        selection.mode = mode
        selections.append(selection)
        return selection.id
    }

    /// Whether any of its selections is one of the photo's measured masks (not drawn).
    public var isMeasured: Bool { selections.contains { $0.autoMask != nil } }

    /// Its brushes' and smart selections' files (`MaskBrush`, `MaskSelected`): what renders it
    /// needs besides the photo's masks.
    public var drawnFiles: [MaskFile] { selections.flatMap(\.files) }

    /// Removes a selection; not the first (the mask's own).
    public mutating func removeSelection(id: UUID) {
        guard let i = selectionIndex(id: id), i > 0 else { return }
        selections.remove(at: i)
    }

    /// The same layer on `id`, its added selections on new ids too (each keeps its own held map).
    func copied(id: UUID) -> Mask {
        var copy = self
        copy.id = id
        for i in copy.selections.indices.dropFirst() { copy.selections[i].id = UUID() }
        return copy
    }
}

/// One selection in a mask (docs/MASKS-PLAN.md M5): one of the photo's auto masks, or a gradient,
/// brush or smart selection made in the mask, inverted or not, with its own Choke and Feather (an
/// auto mask's or smart selection's only), and how it joins the selections before it.
public struct MaskSelection: Codable, Equatable, Sendable, Identifiable {
    /// How it joins the mask so far: the larger of the two, the mask less it, or the two
    /// multiplied (only where both are).
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case add, subtract, intersect

        /// Its name in the editors' menus.
        public var title: String {
            switch self {
            case .add: return "Add"
            case .subtract: return "Subtract"
            case .intersect: return "Intersect"
            }
        }
        /// Its icon on a part's line.
        public var systemImage: String {
            switch self {
            case .add: return "plus.circle"
            case .subtract: return "minus.circle"
            case .intersect: return "circle.circle"
            }
        }
        /// Its sign in a selection's summary ("Sky − Person").
        public var sign: String {
            switch self {
            case .add: return "+"
            case .subtract: return "−"
            case .intersect: return "∩"
            }
        }
    }

    /// Whether its edge isn't at the defaults (Choke and Feather 0): the strips' yellow dot.
    public var edgeChanged: Bool { !steps.isIdentity }

    /// What it's of: one of the photo's auto masks (and which of its versions), or a gradient,
    /// brush or smart selection made in the mask. Stored under `mask`, `gradient`, `brush` or
    /// `selected`.
    public enum Source: Hashable, Sendable {
        case auto(AutoMaskRef)
        case gradient(MaskGradient)
        case brush(MaskBrush)
        case selected(MaskSelected)

        init<K: CodingKey>(from c: KeyedDecodingContainer<K>, auto: K, gradient: K, brush: K, selected: K) throws {
            if let g = try c.decodeIfPresent(MaskGradient.self, forKey: gradient) {
                self = .gradient(g)
            } else if let b = try c.decodeIfPresent(MaskBrush.self, forKey: brush) {
                self = .brush(b)
            } else if let m = try c.decodeIfPresent(MaskSelected.self, forKey: selected) {
                self = .selected(m)
            } else {
                self = .auto(try c.decode(AutoMaskRef.self, forKey: auto))
            }
        }

        func encode<K: CodingKey>(to c: inout KeyedEncodingContainer<K>, auto: K, gradient: K, brush: K, selected: K) throws {
            switch self {
            case .auto(let ref): try c.encode(ref, forKey: auto)
            case .gradient(let g): try c.encode(g, forKey: gradient)
            case .brush(let b): try c.encode(b, forKey: brush)
            case .selected(let m): try c.encode(m, forKey: selected)
            }
        }
    }

    public var id: UUID
    public var source: Source
    public var mode: Mode
    public var inverted: Bool
    /// Choke and Feather on it (docs/MASKS-PLAN.md M4b), before it's combined. An auto mask's or
    /// smart selection's only: a gradient or brush has its own softness.
    public var steps: MaskSteps

    public init(id: UUID = UUID(), source: Source, mode: Mode = .add, inverted: Bool = false, steps: MaskSteps = MaskSteps()) {
        (self.id, self.source, self.mode, self.inverted, self.steps) = (id, source, mode, inverted, steps)
    }

    /// A selection on the region's mask (Background: the Subject inverted; a gradient: a new one,
    /// `MaskGradient.standard`; a brush: nothing painted yet; a smart selection: nothing selected
    /// yet), on a new id.
    public init(_ region: MaskRegion) {
        if region.isGradient {
            self.init(source: .gradient(.standard(region)))
        } else if region == .brush {
            self.init(source: .brush(MaskBrush()))
        } else if region == .selected {
            self.init(source: .selected(MaskSelected()))
        } else {
            self.init(source: .auto(AutoMaskRef(region == .background ? .subject : region)), inverted: region == .background)
        }
    }

    /// Its auto mask; nil for one drawn.
    public var autoMask: AutoMaskRef? {
        if case .auto(let ref) = source { return ref }
        return nil
    }

    /// Its gradient; nil for the rest. Set: replaces a gradient (a nil, or another's, is ignored).
    public var gradient: MaskGradient? {
        get {
            if case .gradient(let g) = source { return g }
            return nil
        }
        set {
            guard let newValue, gradient != nil else { return }
            source = .gradient(newValue)
        }
    }

    /// Its brush; nil for the rest. Set: replaces a brush (a nil, or another's, is ignored).
    public var brush: MaskBrush? {
        get {
            if case .brush(let b) = source { return b }
            return nil
        }
        set {
            guard let newValue, brush != nil else { return }
            source = .brush(newValue)
        }
    }

    /// Its smart selection; nil for the rest. Set: replaces a smart selection (a nil, or another's,
    /// is ignored).
    public var selected: MaskSelected? {
        get {
            if case .selected(let m) = source { return m }
            return nil
        }
        set {
            guard let newValue, selected != nil else { return }
            source = .selected(newValue)
        }
    }

    /// The file of the pixels it renders (a brush's, a smart selection's: its matte once done):
    /// what rendering it needs besides the photo's masks.
    var files: [MaskFile] { (brush?.file ?? selected?.shown).map { [$0] } ?? [] }

    /// Whether it's made in the mask (a gradient, brush or smart selection), not one of the photo's
    /// masks.
    public var isDrawn: Bool { autoMask == nil }

    /// What it's of: its auto mask's region (the Subject for the Background), its gradient's
    /// kind, the brush, or a smart selection.
    public var kind: MaskRegion {
        switch source {
        case .auto(let ref): return ref.kind
        case .gradient(let g): return g.region
        case .brush: return .brush
        case .selected: return .selected
        }
    }

    /// Its auto mask at the version `versions` names for its group, unless it names one already.
    mutating func pin(_ versions: [String: Int]) {
        if case .auto(var ref) = source, ref.version == nil {
            ref.version = versions[ref.group]
            source = .auto(ref)
        }
    }

    /// Its auto mask back on the current version if it's in `groups`.
    mutating func unpin(_ groups: Set<String>) {
        if case .auto(var ref) = source, groups.contains(ref.group) {
            ref.version = nil
            source = .auto(ref)
        }
    }

    private enum CodingKeys: String, CodingKey { case id, mask, mode, inverted, steps, gradient, brush, selected }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        source = try Source(from: c, auto: .mask, gradient: .gradient, brush: .brush, selected: .selected)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .add
        inverted = try c.decodeIfPresent(Bool.self, forKey: .inverted) ?? false
        steps = try c.decodeIfPresent(MaskSteps.self, forKey: .steps) ?? MaskSteps()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try source.encode(to: &c, auto: .mask, gradient: .gradient, brush: .brush, selected: .selected)
        if mode != .add { try c.encode(mode, forKey: .mode) }
        if inverted { try c.encode(inverted, forKey: .inverted) }
        if !steps.isIdentity { try c.encode(steps, forKey: .steps) }
    }

    /// The region whose behaviour it has: its kind, except the Subject inverted, which is the
    /// Background.
    public var region: MaskRegion {
        kind == .subject && inverted ? .background : kind
    }

    /// Whether its mask is inverted on top of what its region measures: any inverted mask but
    /// the Subject, whose inverse the Background is (measured with its own tones).
    public var invertsMask: Bool { inverted && region != .background }

    /// Its region's name (an inverted mask other than the Subject says so).
    public var title: String {
        invertsMask ? "\(region.title) (Inverted)" : region.title
    }
}

/// A layer's steps on its mask (docs/MASKS-PLAN.md M4b), in a fixed order: Choke, then Feather.
/// Each is a share of the picture's long edge, so a mask looks the same at every size.
public struct MaskSteps: Codable, Hashable, Sendable {
    /// −1…1: the mask grown (+) or shrunk (−) by up to `chokeReach`. Done on the stored mask,
    /// before it's laid over the picture.
    public var choke: Double = 0
    /// 0…1: the mask's edge softened by a Gaussian of up to `featherReach` (its sigma). Done on
    /// the mask as laid, so a region's laying along the picture's edges doesn't sharpen it again.
    public var feather: Double = 0

    /// At full Choke, how far the mask grows or shrinks: a share of the long edge (22 px at 1500).
    public static let chokeReach = 0.015
    /// At full Feather, the blur's sigma: a share of the long edge (15 px at 1500).
    public static let featherReach = 0.01

    public init(choke: Double = 0, feather: Double = 0) { (self.choke, self.feather) = (choke, feather) }

    private enum CodingKeys: String, CodingKey { case choke, feather }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        choke = try c.decodeIfPresent(Double.self, forKey: .choke) ?? 0
        feather = try c.decodeIfPresent(Double.self, forKey: .feather) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if choke != 0 { try c.encode(choke, forKey: .choke) }
        if feather != 0 { try c.encode(feather, forKey: .feather) }
    }

    public var isIdentity: Bool { abs(choke) < 0.001 && feather < 0.001 }

    /// The same on the inverse: Choke the other way (growing the Background shrinks the Subject).
    var onInverse: MaskSteps { MaskSteps(choke: -choke, feather: feather) }

    /// `mask` (at its own size) grown or shrunk by Choke.
    func choked(_ mask: CIImage) -> CIImage {
        let e = mask.extent
        guard abs(choke) >= 0.001, !e.isInfinite else { return mask }
        return EditRenderer.morphed(mask, by: choke * Self.chokeReach * max(e.width, e.height))
    }

    /// `mask` (as laid over the picture) softened by Feather.
    func feathered(_ mask: CIImage) -> CIImage {
        let e = mask.extent
        guard feather >= 0.001, !e.isInfinite else { return mask }
        return mask.clampedToExtent().applyingGaussianBlur(sigma: feather * Self.featherReach * max(e.width, e.height)).cropped(to: e)
    }
}

/// An auto mask of the photo (`PhotoMeasurements`) and its version.
public struct AutoMaskRef: Codable, Hashable, Sendable {
    /// Never `.background` (the Subject inverted).
    public var kind: MaskRegion
    /// Nil: the photo's current version, whatever Regenerate makes it (R6: every variant moves to
    /// the new mask). A number only in an edit the editor kept from before a Regenerate (its undo),
    /// so undoing it renders the old mask while the record keeps it (`PhotoMeasurements.earlier`).
    public var version: Int?

    public init(_ kind: MaskRegion, version: Int? = nil) {
        self.kind = kind
        self.version = version
    }

    /// What Regenerate measures and versions together (`PhotoMeasurements.versions`): People
    /// (person, skin and the faces), the Subject, or one scene group.
    public var group: String { kind.maskGroup }
}

extension MaskRegion: Codable {
    /// `a` as the region keeps it: Portrait's Person and Skin their own sliders only (`sliders`),
    /// the rest as they are.
    func keeping(_ a: EditSettings.MaskAdjustments) -> EditSettings.MaskAdjustments {
        guard isPeople else { return a }
        var out = EditSettings.MaskAdjustments()
        for slider in sliders { out[keyPath: slider.keyPath] = a[keyPath: slider.keyPath] }
        return out
    }

    /// People's person or skin: one item in the editors, two layers in the edit.
    public var isPeople: Bool { self == .person || self == .skin }

    /// The editors' name for it.
    public var title: String {
        switch self {
        case .person: return "Person"
        case .people: return "People"
        case .skin: return "Skin"
        case .linearGradient: return "Linear Gradient"
        case .radialGradient: return "Radial Gradient"
        case .brush: return "Brush"
        case .selected: return "Object"
        default: return rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }

    /// What Regenerate measures and versions together: "people" (person, skin and faces),
    /// "subject" (and the Background), or "scene.<group>".
    public var maskGroup: String {
        typealias S = EditMasks.Snapshot
        if let group = sceneGroup { return S.scene(group.rawValue) }
        return measured.isPeople ? S.people : S.subject
    }
}

extension EditSettings {
    /// The mask versions its layers name (`AutoMaskRef.version`), by group; the first layer's if
    /// two differ. Empty when every layer is on the current versions.
    public var maskVersions: [String: Int] {
        var out: [String: Int] = [:]
        for ref in layers.flatMap(\.selections).compactMap(\.autoMask) {
            if let v = ref.version, out[ref.group] == nil { out[ref.group] = v }
        }
        return out
    }

    /// Layers on the current version of a group in `versions` named at it: an edit kept from
    /// before a Regenerate (undo), so it still means the masks it was made on.
    public func pinningMasks(_ versions: [String: Int]) -> EditSettings {
        var s = self
        for i in s.layers.indices {
            for j in s.layers[i].selections.indices { s.layers[i].selections[j].pin(versions) }
        }
        return s
    }

    /// The layers on `groups` back on the current version (after Regenerate).
    public func unpinningMasks(_ groups: Set<String>) -> EditSettings {
        var s = self
        for i in s.layers.indices {
            for j in s.layers[i].selections.indices { s.layers[i].selections[j].unpin(groups) }
        }
        return s
    }

    /// The layers that change the picture, in render order.
    /// The People layers too while a person's own value changes the picture
    /// (docs/PER-PERSON-PLAN.md), All's at nothing.
    public var activeLayers: [Mask] {
        guard !portraitPeople.isEmpty else { return layers.filter(\.isActive) }
        let person = layerIndex(.person).map { layers[$0].id }, skin = layerIndex(.skin).map { layers[$0].id }
        func overridden(_ region: MaskRegion) -> Bool { overrides { $0.layer?.region == region } }
        return layers.filter { $0.isActive || ($0.id == person && overridden(.person)) || ($0.id == skin && overridden(.skin)) }
    }

    /// The first layer that is the region's mask as it is, if any: not one that inverts it (an
    /// inverted Sky adjusts everything but the sky), nor one combining others with it (Sky less
    /// the buildings), nor one drawn. Auto's and the region subscript's layer.
    public func layerIndex(_ region: MaskRegion) -> Int? {
        layers.firstIndex { $0.region == region && !$0.invertsMask && !$0.isCombined && !$0.isDrawn }
    }

    /// Where a new layer on `region` goes: after any drawn one (masks list and render in the order
    /// added), and among the found ones after it by the Masks tool's order (`MaskRegion.toolOrder`;
    /// People's skin straight after its person), so the masks Auto adds list and render in that
    /// order (owner, Dec 9).
    func insertionIndex(_ region: MaskRegion) -> Int {
        let rank = region.toolRank
        let start = layers.lastIndex(where: \.isDrawn).map { $0 + 1 } ?? 0
        return layers[start...].firstIndex { $0.region.toolRank > rank } ?? layers.count
    }

    /// Adds the region's layer (People: the person and their skin), unless there is one.
    /// Returns the (first) layer's index.
    @discardableResult
    public mutating func addLayer(_ region: MaskRegion) -> Int {
        let region = region == .skin ? .person : region
        if let i = layerIndex(region) { return i }
        let i = insertionIndex(region)
        layers.insert(fresh(region), at: i)
        if region == .person, layerIndex(.skin) == nil { layers.insert(fresh(.skin), at: i + 1) }
        return i
    }

    /// A new layer on the region, on a new id if its region's is taken (a layer turned into
    /// another region, inverted; another layer on the same mask).
    func fresh(_ region: MaskRegion) -> Mask {
        var layer = Mask(region)
        if layers.contains(where: { $0.id == layer.id }) { layer.id = UUID() }
        return layer
    }

    /// Removes a layer (People: the person and their skin together).
    public mutating func removeLayer(id: UUID) {
        guard let layer = layers.first(where: { $0.id == id }) else { return }
        if layer.kind.isPeople {
            layers.removeAll { $0.kind.isPeople }
        } else {
            layers.removeAll { $0.id == id }
        }
    }

    /// Edits from version 16 and before: one layer per region in use, in `MaskRegion` order, on
    /// the current version of each auto mask; Background the Subject inverted; People's person and skin
    /// both when either is in use (docs/MASKS-PLAN.md, Migration).
    static func migratedLayers(_ regions: [MaskRegion: MaskAdjustments]) -> [Mask] {
        let peopleInUse = [MaskRegion.person, .skin].contains { !(regions[$0]?.isIdentity ?? true) }
        return MaskRegion.allCases.compactMap { region in
            let a = regions[region] ?? MaskAdjustments()
            let inUse = region.isPeople ? peopleInUse : !a.isIdentity
            return inUse ? Mask(region, adjustments: a) : nil
        }
    }
}
