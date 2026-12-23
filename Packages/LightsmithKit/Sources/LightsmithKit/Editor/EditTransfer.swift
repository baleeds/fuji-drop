import CoreGraphics
import Foundation

// Copy and paste of an edit, and the presets built on it (docs/PRESETS-PLAN.md): the groups a
// paste is chosen by, Off · Fixed · Auto for each, and what lands on each target.

extension EditSettings {
    /// The groups a paste or a preset is chosen by (the plan's table). Not the editor's `Part`s:
    /// white balance has its own switch here, and Faces takes the People and Skin layers.
    public enum Group: String, CaseIterable, Codable, Sendable {
        case look, light, whiteBalance, colour, regions, faces, detail, geometry

        public var title: String {
            switch self {
            case .look: return "Look"
            case .light: return "Light"
            case .whiteBalance: return "White Balance"
            case .colour: return "Color"
            case .regions: return "Regions"
            case .faces: return "Faces"
            case .detail: return "Detail"
            case .geometry: return "Geometry"
            }
        }

        /// Auto never sets the look, so an offset from Auto means nothing there: Off or as is.
        public var takesAuto: Bool { self != .look }

        /// Its mode before any paste, and what the sheet's Defaults button goes back to.
        public var defaultMode: GroupMode {
            switch self {
            case .look, .detail: return .fixed
            case .light, .whiteBalance, .colour, .regions, .faces: return .auto
            case .geometry: return .off
            }
        }

        /// The auto-mask regions it pastes: Portrait's Person and Skin with Faces, the rest (the
        /// People mask too) with Regions.
        public var regions: [MaskRegion] {
            switch self {
            case .faces: return MaskRegion.allCases.filter(\.isPeople)
            case .regions: return MaskRegion.found.filter { !$0.isPeople }
            default: return []
            }
        }
    }

    /// A white balance in Kelvin and tint: a photo's as shot, which an edit's nil stands for.
    public struct Balance: Codable, Equatable, Sendable {
        public var kelvin: Double
        public var tint: Double

        public init(kelvin: Double, tint: Double) { (self.kelvin, self.tint) = (kelvin, tint) }
    }
}

/// How a group is pasted. Fixed: the source's values. Auto: the source's difference from its own
/// Auto, added to the target's Auto. For Look, Fixed is "as is".
public enum GroupMode: String, CaseIterable, Codable, Sendable {
    case off, fixed, auto
}

/// What a paste copies: a mode per group, gradients and custom masks or not, and where it lands.
/// Remembered per device between pastes; a preset holds its modes the same way.
public struct PasteChoices: Codable, Equatable, Sendable {
    /// By the group's name, so a group a later app adds doesn't stop older choices decoding.
    private var modes: [String: GroupMode]
    /// Gradients, and masks made of regions and gradients, in Regions. Brushes and smart
    /// selections are never copied: they belong to the photo they were drawn on.
    public var gradients: Bool
    /// Paste onto a new variant of each photo instead of its main one.
    public var newVariant: Bool

    public init(_ modes: [EditSettings.Group: GroupMode] = [:], gradients: Bool = false, newVariant: Bool = false) {
        self.modes = Dictionary(uniqueKeysWithValues: modes.map { ($0.key.rawValue, $0.value) })
        (self.gradients, self.newVariant) = (gradients, newVariant)
    }

    private enum CodingKeys: String, CodingKey { case modes, gradients, newVariant }

    /// Leniently: a mode a later app added is dropped (that group at its default), and a choice
    /// missing is at its default, so remembered choices and presets survive app versions.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decodeIfPresent([String: String].self, forKey: .modes) ?? [:]
        modes = raw.compactMapValues(GroupMode.init(rawValue:))
        gradients = try c.decodeIfPresent(Bool.self, forKey: .gradients) ?? false
        newVariant = try c.decodeIfPresent(Bool.self, forKey: .newVariant) ?? false
    }

    /// The choices before any paste, and what the sheet's Defaults button goes back to.
    public static let defaults = PasteChoices([:])

    /// The choices remembered under `key` (per device: only presets sync), else the defaults.
    public static func remembered(_ key: String, in defaults: UserDefaults = .standard) -> PasteChoices {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(PasteChoices.self, from: $0) } ?? .defaults
    }

    /// Remembers these choices under `key`.
    public func remember(_ key: String, in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: key)
    }

    public subscript(group: EditSettings.Group) -> GroupMode {
        get {
            let mode = modes[group.rawValue] ?? group.defaultMode
            return mode == .auto && !group.takesAuto ? .fixed : mode
        }
        set { modes[group.rawValue] = newValue }
    }
}

/// What can't be pasted onto a target until the caller fills it in.
public enum PasteError: Error, Equatable, Sendable {
    /// An Auto-based group, and the target has no Auto baseline: run Auto on it first.
    case needsTargetAuto
    /// An Auto-based white balance where a photo's edit is as shot, and its as shot isn't known.
    case needsAsShot
}

/// A photo a paste lands on, as `CopiedEdit.applied(onto:choices:)` needs it.
public struct PasteTarget: Sendable {
    public var settings: EditSettings
    /// Its Auto baseline (`Variant.auto`).
    public var auto: EditSettings?
    public var asShot: EditSettings.Balance?
    /// Its pixel size before any crop or rotation, for a Fixed crop's aspect ratio.
    public var size: CGSize?
    /// The auto-mask regions found in it (`EditMasks.regions`, Skin with
    /// People); nil when not known (every region is taken as found).
    public var regions: Set<MaskRegion>?
    /// Whether faces were found in it (`EditMasks.hasFaces`), which Face Enhance works on; nil
    /// when not known (taken as found).
    public var hasFaces: Bool?

    public init(settings: EditSettings, auto: EditSettings? = nil, asShot: EditSettings.Balance? = nil,
                size: CGSize? = nil, regions: Set<MaskRegion>? = nil, hasFaces: Bool? = nil) {
        (self.settings, self.auto, self.asShot, self.size, self.regions) = (settings, auto, asShot, size, regions)
        self.hasFaces = hasFaces
    }
}

/// An edit as copied (⌘C) or saved in a preset: its settings and its Auto baseline at that
/// moment, so editing the source afterwards doesn't change what's pasted.
public struct CopiedEdit: Codable, Equatable, Sendable {
    public var settings: EditSettings
    /// The source's Auto baseline; nil greys out Auto-based (those groups paste Fixed).
    public var auto: EditSettings?
    public var asShot: EditSettings.Balance?
    /// The source's pixel size before any crop or rotation.
    public var size: CGSize?
    /// The camera, for the sheet's warning when a paste mixes cameras.
    public var camera: String?

    public init(settings: EditSettings, auto: EditSettings? = nil, asShot: EditSettings.Balance? = nil,
                size: CGSize? = nil, camera: String? = nil) {
        (self.settings, self.auto, self.asShot, self.size, self.camera) = (settings, auto, asShot, size, camera)
    }

    /// `settings` and `auto` of a photo whose original is `source` (its as shot and size).
    public init(settings: EditSettings, auto: EditSettings?, source: EditRenderer.Source, camera: String?) {
        self.init(settings: settings, auto: auto, asShot: .init(kelvin: source.asShotTemperature, tint: source.asShotTint),
                  size: source.size, camera: camera)
    }

    public var hasAuto: Bool { auto != nil }

    /// Whether a sheet offers Auto for `group`: not Look; the rest only with a baseline to
    /// compare with, but Geometry's Auto is each photo's own (`mode`).
    public func offersAuto(_ group: EditSettings.Group) -> Bool {
        group.takesAuto && (hasAuto || group == .geometry)
    }

    /// Whether pasting onto photos from `cameras` mixes cameras (the sheet's warning: base
    /// exposures differ, so Fixed Light lands differently). Unknown cameras don't count.
    public func mixesCameras(_ cameras: Set<String>) -> Bool {
        guard let camera else { return false }
        return cameras.contains { $0 != camera }
    }

    /// The mode `group` is pasted with: Auto falls back to Fixed when the source has no baseline.
    /// Not Geometry: its Auto is the target's own upright, which doesn't need the source's.
    public func mode(_ group: EditSettings.Group, in choices: PasteChoices) -> GroupMode {
        let mode = choices[group]
        return mode == .auto && !hasAuto && group != .geometry ? .fixed : mode
    }

    /// The sheet's All row for `choices`: Off or Fixed when every group pastes so; Auto when
    /// every group that offers Auto takes it and the rest are Fixed; nil (nothing picked) when
    /// the groups differ.
    public func allMode(in choices: PasteChoices) -> GroupMode? {
        let modes = EditSettings.Group.allCases.map { mode($0, in: choices) }
        if modes.allSatisfy({ $0 == .off }) { return .off }
        if modes.allSatisfy({ $0 == .fixed }) { return .fixed }
        if modes.contains(.auto), EditSettings.Group.allCases.allSatisfy({ mode($0, in: choices) == allAuto($0) }) { return .auto }
        return nil
    }

    /// `choices` with the All row set to `mode`: Off or Fixed sets every group so; Auto sets
    /// every group that offers it, the rest Fixed.
    public func settingAll(_ mode: GroupMode, in choices: PasteChoices) -> PasteChoices {
        var all = choices
        for g in EditSettings.Group.allCases { all[g] = mode == .auto ? allAuto(g) : mode }
        return all
    }

    private func allAuto(_ group: EditSettings.Group) -> GroupMode { offersAuto(group) ? .auto : .fixed }

    /// Whether pasting with `choices` needs to know each target's regions and faces
    /// (`PasteTarget.regions`, `hasFaces`).
    public func needsTargetRegions(_ choices: PasteChoices) -> Bool {
        [.regions, .faces].contains { mode($0, in: choices) != .off }
    }

    /// Whether pasting with `choices` needs each target's Auto baseline.
    public func needsTargetAuto(_ choices: PasteChoices) -> Bool {
        EditSettings.Group.allCases.contains { mode($0, in: choices) == .auto }
    }

    /// `target`'s settings with this edit pasted (the plan's steps): Look and Fixed groups as
    /// values; Auto groups as the target's Auto plus this edit's offset from its own, clamped to
    /// the sliders; regions merged by region. Base exposure, focal length, brushes, smart
    /// selections and removals stay the target's.
    public func applied(onto target: PasteTarget, choices: PasteChoices) throws -> EditSettings {
        if target.auto == nil, needsTargetAuto(choices) { throw PasteError.needsTargetAuto }
        var paste = Paste(copied: self, target: target, gradients: choices.gradients)
        for group in EditSettings.Group.allCases {
            let mode = mode(group, in: choices)
            if mode != .off { try paste.apply(group, auto: mode == .auto) }
        }
        return paste.result
    }
}

/// One paste onto one target.
private struct Paste {
    let copied: CopiedEdit
    let sourceAuto: EditSettings
    let target: PasteTarget
    /// The target's Auto; only read for Auto groups, which `applied` checks it has.
    let targetAuto: EditSettings
    let gradients: Bool
    var result: EditSettings

    init(copied: CopiedEdit, target: PasteTarget, gradients: Bool) {
        (self.copied, self.target, self.gradients) = (copied, target, gradients)
        sourceAuto = copied.auto ?? copied.settings
        targetAuto = target.auto ?? target.settings
        result = target.settings
    }

    private var source: EditSettings { copied.settings }

    /// The sliders Auto sets (`AutoAdjust`, `AutoRegions`), each with its group and range: an
    /// Auto-based group shifts these and takes the rest of its settings as values.
    private static let autoSets: [(EditSettings.Group, WritableKeyPath<EditSettings, Double>, ClosedRange<Double>)] = [
        (.light, \.exposure, SliderRange.exposure), (.light, \.highlights, SliderRange.standard),
        (.light, \.shadows, SliderRange.standard), (.light, \.dehaze, SliderRange.standard),
        (.colour, \.vibrance, SliderRange.standard), (.colour, \.saturation, SliderRange.standard),
        (.detail, \.texture, SliderRange.standard), (.detail, \.clarity, SliderRange.standard),
        (.detail, \.sharpening, SliderRange.standard),
        (.faces, \.faceSkin, SliderRange.unit), (.faces, \.faceBlemishes, SliderRange.unit),
        (.faces, \.faceEyeWhites, SliderRange.unit),
        (.faces, \.faceIris, SliderRange.unit),
        (.faces, \.faceTeeth, SliderRange.unit), (.faces, \.faceLips, SliderRange.unit),
        (.faces, \.faceHairDefinition, SliderRange.unit), (.faces, \.faceHairColor, SliderRange.unit),
        (.faces, \.faceBrowShadow, SliderRange.unit),
        (.faces, \.faceUnderEyes, SliderRange.unit),
    ]

    mutating func apply(_ group: EditSettings.Group, auto: Bool) throws {
        // Values first; an Auto group then shifts what Auto sets.
        switch group {
        case .look:
            result.copy(.stock, from: source)
        case .light:
            // White balance has its own group.
            let balance = (result.temperature, result.tint)
            result.copy(.light, from: source)
            (result.temperature, result.tint) = balance
            copy(\.shadowsLocal)
            copy(\.highlightsLocal)
        case .whiteBalance:
            if auto { return try shiftWhiteBalance() }
            copy(\.temperature)
            copy(\.tint)
        case .colour:
            result.copy(.color, from: source)
        case .faces:
            // Face Enhance only where the target has faces; the People layers by region below.
            if target.hasFaces ?? true {
                for (g, path, _) in Self.autoSets where g == .faces { copy(path) }
            } else {
                mergeRegions(group.regions, auto: auto)
                return
            }
        case .regions:
            if gradients { copyCustomLayers() }
        case .detail:
            // Noise reduction stays the target's: it's set for each photo's ISO. So do Vignetting
            // and Distortion: they're for the target's own lens (an older edit's none would turn
            // them off).
            let (noise, lensShading, lensDistortion) = (result.noise, result.lensShading, result.lensDistortion)
            result.copy(.detail, from: source)
            (result.noise, result.lensShading, result.lensDistortion) = (noise, lensShading, lensDistortion)
        case .geometry:
            if auto {
                // The target's own upright, with its own crop.
                for path in [\EditSettings.straighten, \.vertical, \.horizontal] { result[keyPath: path] = targetAuto[keyPath: path] }
            } else {
                result.copy(.geometry, from: source)
                result.crop = Self.crop(source.crop, from: copied.size, to: target.size)
            }
            return
        }
        mergeRegions(group.regions, auto: auto)
        guard auto else { return }
        for (g, path, range) in Self.autoSets where g == group {
            let offset = source[keyPath: path] - sourceAuto[keyPath: path]
            result[keyPath: path] = Self.clamp(targetAuto[keyPath: path] + offset, range)
        }
    }

    private mutating func copy<T>(_ path: WritableKeyPath<EditSettings, T>) {
        result[keyPath: path] = source[keyPath: path]
    }

    private static func clamp(_ v: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(v, range.lowerBound), range.upperBound)
    }

    /// Temperature as an offset in mireds, tint as an offset in its units, each within the
    /// target's slider (its as shot ± the slider's reach). An unchanged half stays the target's
    /// Auto's, as shot included.
    private mutating func shiftWhiteBalance() throws {
        let k = EditRenderer.Source.temperatureSliderMireds
        result.temperature = try Self.shifted(source.temperature, from: sourceAuto.temperature, onto: targetAuto.temperature,
                                              sourceShot: copied.asShot?.kelvin, targetShot: target.asShot?.kelvin, reach: k,
                                              offset: { v, shot in 1e6 / shot - 1e6 / v },
                                              value: { o, shot in EditRenderer.Source.kelvin(shot, miredOffset: o) })
        result.tint = try Self.shifted(source.tint, from: sourceAuto.tint, onto: targetAuto.tint,
                                       sourceShot: copied.asShot?.tint, targetShot: target.asShot?.tint,
                                       reach: EditRenderer.Source.tintSliderUnits,
                                       offset: { v, shot in v - shot }, value: { o, shot in shot + o })
    }

    /// One half of white balance: `onto` moved by `value − from`, measured as offsets from as
    /// shot (nil is as shot), kept within the target's as shot ± `reach`.
    private static func shifted(_ value: Double?, from base: Double?, onto: Double?, sourceShot: Double?, targetShot: Double?,
                                reach: Double, offset: (Double, Double) -> Double,
                                value make: (Double, Double) -> Double) throws -> Double? {
        guard value != base else { return onto }
        // The source's as shot is needed only where it stands in for a nil: a difference
        // between two set values doesn't depend on it.
        guard let targetShot, let shot = sourceShot ?? (base == nil ? nil : value) else { throw PasteError.needsAsShot }
        let moved = offset(value ?? shot, shot) - offset(base ?? shot, shot)
        return make(clamp(offset(onto ?? targetShot, targetShot) + moved, -reach...reach), targetShot)
    }

    // MARK: Regions

    /// Merge by region: a region the source has replaces the target's (adjustments and edge), a
    /// region the source deleted from its Auto is removed, the target's other layers stay. A
    /// region not found in the target is skipped.
    private mutating func mergeRegions(_ regions: [MaskRegion], auto: Bool) {
        for region in regions where target.regions?.contains(region.measured) ?? true {
            let base = sourceAuto.layerIndex(region).map { sourceAuto.layers[$0] }
            guard let i = source.layerIndex(region) else {
                // Deleted by hand after Auto made it, in either mode; seen only when the source
                // has a baseline. Not when the layer is still there but inverted or combined
                // (no longer the plain region): then the target's stays. Only this region's
                // layer goes, not its People partner.
                if let base, !source.layers.contains(where: { $0.id == base.id }),
                   let j = result.layerIndex(region) { result.layers.remove(at: j) }
                continue
            }
            let layer = source.layers[i]
            guard auto else {
                setLayer(region, layer.adjustments, layer.steps)
                continue
            }
            // A layer Auto didn't make is an offset from no change.
            let from = base?.adjustments ?? .init(), fromSteps = base?.steps ?? MaskSteps()
            let ontoLayer = targetAuto.layerIndex(region).map { targetAuto.layers[$0] }
            let onto = ontoLayer?.adjustments ?? .init(), ontoSteps = ontoLayer?.steps ?? MaskSteps()
            // The sliders shifted; anything else the layer keeps as a value, as Fixed does.
            var adjustments = layer.adjustments
            for slider in region.sliders {
                let path = slider.keyPath
                let offset = layer.adjustments[keyPath: path] - from[keyPath: path]
                adjustments[keyPath: path] = Self.clamp(onto[keyPath: path] + offset, slider.range(in: region))
            }
            let choke = Self.clamp(ontoSteps.choke + layer.steps.choke - fromSteps.choke, SliderRange.standard)
            setLayer(region, adjustments, MaskSteps(choke: choke, feather: layer.steps.feather))
        }
    }

    private mutating func setLayer(_ region: MaskRegion, _ adjustments: EditSettings.MaskAdjustments, _ steps: MaskSteps) {
        result[region] = adjustments
        if let i = result.layerIndex(region) { result.layers[i].steps = steps }
    }

    /// The source's other layers (gradients, and masks combined from regions and gradients) as
    /// values, replacing a layer of the same id (an earlier paste of them); never brushes or
    /// smart selections. Their regions are on the target's current masks.
    private mutating func copyCustomLayers() {
        let plain = Set(MaskRegion.found.compactMap { source.layerIndex($0) })
        for (i, layer) in source.layers.enumerated() where !plain.contains(i) {
            // Regions and gradients only; never People (Faces' own), nor a region not in the target.
            guard layer.selections.allSatisfy({ selection in
                if selection.gradient != nil { return true }
                guard let kind = selection.autoMask?.kind else { return false }
                return !kind.isPeople && (target.regions?.contains(kind.measured) ?? true)
            }) else { continue }
            var copy = layer
            for j in copy.selections.indices {
                if let group = copy.selections[j].autoMask?.group { copy.selections[j].unpin([group]) }
            }
            // A region's first layer keeps the region's id when inverted or combined: never put
            // over the target's plain layer of that region, but on an id of its own.
            let plainIDs = Set(MaskRegion.found.compactMap { result.layerIndex($0).map { result.layers[$0].id } })
            if plainIDs.contains(copy.id) { copy.id = Self.pastedID(copy.id) }
            if let j = result.layerIndex(id: copy.id) {
                result.layers[j] = copy
            } else if copy.isDrawn {
                // In the editor's order: drawn layers first, then regions by tool.
                result.layers.insert(copy, at: result.layers.lastIndex(where: \.isDrawn).map { $0 + 1 } ?? 0)
            } else {
                result.layers.insert(copy, at: result.insertionIndex(copy.region))
            }
        }
    }

    /// The id a custom layer is pasted on when its own is a plain layer's in the target: the
    /// same each time (so pasting again replaces it), never a region's.
    static func pastedID(_ id: UUID) -> UUID {
        var bytes = id.uuid
        bytes.15 ^= 0xA5
        return UUID(uuid: bytes)
    }

    // MARK: Geometry

    /// A Fixed crop as the largest centred crop of the same aspect ratio, turned to match the
    /// target when the source's crop ran with its photo's long side. Full stays full; without
    /// both sizes, the crop as it was.
    static func crop(_ crop: EditSettings.Crop, from sourceSize: CGSize?, to targetSize: CGSize?) -> EditSettings.Crop {
        let c = crop.clamped
        guard !c.isFull else { return .full }
        guard let s = sourceSize, let t = targetSize, s.width > 0, s.height > 0, t.width > 0, t.height > 0 else { return c }
        var aspect = c.width * s.width / (c.height * s.height)
        let withPhoto = (aspect >= 1) == (s.width >= s.height)
        if withPhoto, (s.width >= s.height) != (t.width >= t.height) { aspect = 1 / aspect }
        let photo = t.width / t.height
        let (w, h) = aspect > photo ? (1, photo / aspect) : (aspect / photo, 1)
        return EditSettings.Crop(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }
}
