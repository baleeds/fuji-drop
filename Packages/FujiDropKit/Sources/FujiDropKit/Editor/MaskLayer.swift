import CoreImage
import Foundation

/// One mask in an edit (docs/MASKS-PLAN.md M3): the photo's auto mask it's made from, a name,
/// whether it's inverted, and the adjustments inside it. An edit's layers render in order, each
/// seeing the ones before it.
///
/// People is two layers kept side by side, the person and their skin (`MaskRegion.person`, then
/// `.skin`), shown as one item with Face Enhance. Background is the Subject inverted.
public struct MaskLayer: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// The auto mask, and which of its versions (usually the current one).
    public var mask: AutoMaskRef
    /// The user's name for it; nil shows the mask's own (`title`).
    public var name: String?
    public var inverted: Bool
    public var adjustments: EditSettings.MaskAdjustments
    /// What's done to the mask before its adjustments (docs/MASKS-PLAN.md M4b): Choke and Feather.
    public var steps = MaskSteps()

    public init(id: UUID = UUID(), mask: AutoMaskRef, name: String? = nil, inverted: Bool = false,
                adjustments: EditSettings.MaskAdjustments = .init()) {
        (self.id, self.mask, self.name, self.inverted, self.adjustments) = (id, mask, name, inverted, adjustments)
    }

    private enum CodingKeys: String, CodingKey { case id, mask, name, inverted, adjustments, steps }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        mask = try c.decode(AutoMaskRef.self, forKey: .mask)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        inverted = try c.decode(Bool.self, forKey: .inverted)
        adjustments = try c.decode(EditSettings.MaskAdjustments.self, forKey: .adjustments)
        // Layers from before version 18 have none.
        steps = try c.decodeIfPresent(MaskSteps.self, forKey: .steps) ?? MaskSteps()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(mask, forKey: .mask)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(inverted, forKey: .inverted)
        try c.encode(adjustments, forKey: .adjustments)
        // Left out when there are none, so the layer reads as before.
        if !steps.isIdentity { try c.encode(steps, forKey: .steps) }
    }

    /// A new layer on the region's mask: Background is the Subject inverted. Its id is the
    /// region's own (`regionID`), so an old edit decodes to the same layers every time, and Auto
    /// run twice makes equal edits.
    public init(_ region: MaskRegion, adjustments: EditSettings.MaskAdjustments = .init()) {
        self.init(id: Self.regionID(region), mask: AutoMaskRef(region == .background ? .subject : region),
                  inverted: region == .background, adjustments: adjustments)
    }

    /// The fixed id of a region's first layer.
    static func regionID(_ region: MaskRegion) -> UUID {
        let n = MaskRegion.allCases.firstIndex(of: region) ?? 0
        return UUID(uuidString: String(format: "6D61736B-0000-4000-8000-%012X", n + 1))!
    }

    /// The region whose behaviour it takes (its sliders, Show Mask colour, tones, Exposure
    /// range): its mask's, except the Subject inverted, which is the Background.
    public var region: MaskRegion {
        mask.kind == .subject && inverted ? .background : mask.kind
    }

    /// Whether its mask is inverted on top of what its region measures: any inverted mask but
    /// the Subject, whose inverse the Background is (measured with its own tones).
    public var invertsMask: Bool { inverted && region != .background }

    /// Its name, else its region's (an inverted mask other than the Subject says so).
    public var title: String {
        if let name, !name.isEmpty { return name }
        return invertsMask ? "\(region.title) (Inverted)" : region.title
    }

    /// Whether it changes the picture.
    public var isActive: Bool { !adjustments.isIdentity }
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

    /// `mask` (at its own size) grown or shrunk by Choke.
    func choked(_ mask: CIImage) -> CIImage {
        let e = mask.extent
        guard abs(choke) >= 0.001, !e.isInfinite else { return mask }
        let radius = abs(choke) * Self.chokeReach * max(e.width, e.height)
        return mask.clampedToExtent()
            .applyingFilter(choke > 0 ? "CIMorphologyMaximum" : "CIMorphologyMinimum", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: e)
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
    /// `a` as the region keeps it: People's person its tone only and its skin its own sliders
    /// (as the People fields before layers did), the rest as they are.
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
        case .person: return "People"
        case .skin: return "Skin"
        default: return rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }

    /// What Regenerate measures and versions together: "people" (person, skin and faces),
    /// "subject" (and the Background), or "scene.<group>".
    public var maskGroup: String {
        typealias S = EditMasks.Snapshot
        if let group = sceneGroup { return S.scene(group.rawValue) }
        return isPeople ? S.people : S.subject
    }
}

extension EditSettings {
    /// The mask versions its layers name (`AutoMaskRef.version`), by group; the first layer's if
    /// two differ. Empty when every layer is on the current versions.
    public var maskVersions: [String: Int] {
        var out: [String: Int] = [:]
        for layer in layers { if let v = layer.mask.version, out[layer.mask.group] == nil { out[layer.mask.group] = v } }
        return out
    }

    /// Layers on the current version of a group in `versions` named at it: an edit kept from
    /// before a Regenerate (undo), so it still means the masks it was made on.
    public func pinningMasks(_ versions: [String: Int]) -> EditSettings {
        var s = self
        for i in s.layers.indices where s.layers[i].mask.version == nil {
            s.layers[i].mask.version = versions[s.layers[i].mask.group]
        }
        return s
    }

    /// The layers on `groups` back on the current version (after Regenerate).
    public func unpinningMasks(_ groups: Set<String>) -> EditSettings {
        var s = self
        for i in s.layers.indices where groups.contains(s.layers[i].mask.group) { s.layers[i].mask.version = nil }
        return s
    }

    /// The layers that change the picture, in render order.
    public var activeLayers: [MaskLayer] { layers.filter(\.isActive) }

    /// The first layer taking the region's behaviour (`MaskLayer.region`), if any: not one that
    /// inverts its mask (an inverted Sky adjusts everything but the sky).
    public func layerIndex(_ region: MaskRegion) -> Int? {
        layers.firstIndex { $0.region == region && !$0.invertsMask }
    }

    /// Where a new layer on `region` goes: by `MaskRegion` order among the layers there (People's
    /// skin straight after its person), so an edit made region by region renders as before M3.
    func insertionIndex(_ region: MaskRegion) -> Int {
        let order = MaskRegion.allCases
        let rank = order.firstIndex(of: region) ?? order.count
        return layers.firstIndex { (order.firstIndex(of: $0.region) ?? order.count) > rank } ?? layers.count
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
    func fresh(_ region: MaskRegion) -> MaskLayer {
        var layer = MaskLayer(region)
        if layers.contains(where: { $0.id == layer.id }) { layer.id = UUID() }
        return layer
    }

    /// Removes a layer (People: the person and their skin together).
    public mutating func removeLayer(id: UUID) {
        guard let layer = layers.first(where: { $0.id == id }) else { return }
        if layer.mask.kind.isPeople {
            layers.removeAll { $0.mask.kind.isPeople }
        } else {
            layers.removeAll { $0.id == id }
        }
    }

    /// Edits from version 16 and before: one layer per region in use, in `MaskRegion` order, on
    /// the current version of each auto mask; Background the Subject inverted; People's person and skin
    /// both when either is in use (docs/MASKS-PLAN.md, Migration).
    static func migratedLayers(_ regions: [MaskRegion: MaskAdjustments]) -> [MaskLayer] {
        let peopleInUse = [MaskRegion.person, .skin].contains { !(regions[$0]?.isIdentity ?? true) }
        return MaskRegion.allCases.compactMap { region in
            let a = regions[region] ?? MaskAdjustments()
            let inUse = region.isPeople ? peopleInUse : !a.isIdentity
            return inUse ? MaskLayer(region, adjustments: a) : nil
        }
    }
}
