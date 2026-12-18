import CoreImage
import Foundation

/// An item of the Masks tool (docs/MASKS-PLAN.md M3; both editors): one layer, or People (the
/// person layer, its skin layer and Face Enhance) as one.
public struct MaskItem: Identifiable, Equatable, Sendable {
    /// The layer; People: the person, then the skin.
    public fileprivate(set) var layers: [Mask]

    public var id: UUID { layers[0].id }
    /// Whether the layer with `id` is one of its layers.
    public func has(layer id: UUID?) -> Bool { layers.contains { $0.id == id } }
    /// The layer the item's name, Invert and Show Mask colour follow (People: the person).
    public var main: Mask { layers[0] }
    public var isPeople: Bool { main.kind.isPeople }
    public var title: String { main.title }
    public var systemImage: String { main.region.systemImage }
    /// Its part with `id`, else its first: the one whose controls the Selection strips show.
    public func selection(id: UUID?) -> MaskSelection {
        main.selections.first { $0.id == id } ?? main.selections[0]
    }
    /// What it's made of, in a line, for the Selection strips: "Sky − Person".
    public var selectionSummary: String {
        main.selections.enumerated().map { i, s in i == 0 ? s.title : "\(s.mode.sign) \(s.title)" }.joined(separator: " ")
    }
    /// The mask groups Regenerate measures again for it (`MaskRegion.maskGroup`): its auto
    /// masks'. None for drawn ones only.
    public var groups: Set<String> { Set(layers.flatMap(\.selections).compactMap { $0.autoMask?.group }) }

    /// Whether it can be adjusted, given the photo's masks (nil: not found yet): its own selection
    /// found in this photo (People: or a face); one drawn (a gradient, a brush) always.
    public func isAvailable(in masks: EditMasks?) -> Bool {
        main.isDrawn || (masks?.has(self) ?? false)
    }
}

extension EditSettings {
    /// The Masks tool's items, in the order they render, which is the order they were added
    /// (owner, Dec 9; Auto adds its masks in `MaskRegion.toolOrder`): each layer, People's skin
    /// joined to its person.
    public var maskItems: [MaskItem] {
        var items: [MaskItem] = []
        for layer in layers {
            if layer.kind == .skin, let last = items.last, last.main.kind == .person, last.layers.count == 1 {
                items[items.count - 1].layers.append(layer)
            } else {
                items.append(MaskItem(layers: [layer]))
            }
        }
        return items
    }

    /// The Masks list where Portrait has the person and their skin (docs/PORTRAIT-PLAN.md; both
    /// editors): every item but those two. A People mask (`MaskRegion.people`) is listed.
    public var listedMaskItems: [MaskItem] { maskItems.filter { !$0.isPeople } }

    /// The listed item holding the layer `selected` (an editor's selection), else the first.
    public func listedMaskItem(selected: UUID?) -> MaskItem? {
        let items = listedMaskItems
        return items.first { $0.has(layer: selected) } ?? items.first
    }

    /// The item holding the layer with `id`.
    public func maskItem(containing id: UUID) -> MaskItem? { maskItems.first { $0.has(layer: id) } }

    /// Portrait's Person and Skin can be adjusted (both editors): a person was found (`masks`; nil
    /// until they are), or they're in use.
    public func portraitHasPeople(found masks: EditMasks?) -> Bool {
        masks?.hasPersonMask == true || !self[.person].isIdentity || !self[.skin].isIdentity
    }

    /// Its Face, Eyes, Mouth and Hair can: a face was found, or they're in use.
    public func portraitHasFaces(found masks: EditMasks?) -> Bool { masks?.hasFaces == true || usesFaces }

    /// The Portrait tab shows: the photo has people or faces (`photoHasPeople`, checked as it
    /// opens, `PhotoReading.hasPeople`), or Portrait can be adjusted.
    public func showsPortrait(photoHasPeople: Bool, found masks: EditMasks?) -> Bool {
        photoHasPeople || portraitHasPeople(found: masks) || portraitHasFaces(found: masks)
    }

    /// The picture a mask's colour editor reads (its dropper, its hue strip): the colour editor's
    /// input (`colourEditorInput`), without the layer `id`'s own ranges either.
    public func colourEditorInput(withoutLayer id: UUID?) -> EditSettings {
        var s = self
        if let id { s[layer: id].colorStudio = ColorStudio() }
        return s.colourEditorInput
    }

    /// Portrait's Reset: its Person, Skin and Face Enhance at none, and everyone's own values
    /// gone; the layers stay.
    public mutating func resetPortrait() {
        // At none, the region subscript adds no layer.
        for region in [MaskRegion.person, .skin] { self[region] = MaskAdjustments() }
        clearFaceEnhance()
        portraitPeople = []
    }

    /// The adjustments of the layer with `id` (none if there's no such layer; set: ignored then):
    /// what a layer's sliders bind to.
    public subscript(layer id: UUID) -> MaskAdjustments {
        get { layerIndex(id: id).map { layers[$0].adjustments } ?? MaskAdjustments() }
        set { if let i = layerIndex(id: id) { layers[i].adjustments = newValue } }
    }

    /// Where selection `selection` of the layer with `layer` is: the layer's index and its.
    private func selectionPath(_ layer: UUID, _ selection: UUID) -> (Int, Int)? {
        guard let i = layerIndex(id: layer), let j = layers[i].selectionIndex(id: selection) else { return nil }
        return (i, j)
    }

    /// The steps of selection `selection` of the layer with `layer` (none if there's no such
    /// selection; set: ignored then): what a selection's edge sliders bind to.
    public subscript(steps layer: UUID, selection selection: UUID) -> MaskSteps {
        get { selectionPath(layer, selection).map { layers[$0].selections[$1].steps } ?? MaskSteps() }
        set { if let (i, j) = selectionPath(layer, selection) { layers[i].selections[j].steps = newValue } }
    }

    /// The gradient of selection `selection` of the layer with `layer` (nil if there's no such
    /// selection or it isn't drawn; set: ignored then, and nil ignored): what a gradient's handles
    /// and Feather bind to.
    public subscript(gradient layer: UUID, selection selection: UUID) -> MaskGradient? {
        get { selectionPath(layer, selection).flatMap { layers[$0].selections[$1].gradient } }
        set {
            guard let newValue, let (i, j) = selectionPath(layer, selection),
                  layers[i].selections[j].kind == newValue.region else { return }
            layers[i].selections[j].gradient = newValue
        }
    }

    /// The brush of selection `selection` of the layer with `layer` (nil if there's no such
    /// selection or it isn't a brush; set: ignored then, and nil ignored): what painting sets.
    public subscript(brush layer: UUID, selection selection: UUID) -> MaskBrush? {
        get { selectionPath(layer, selection).flatMap { layers[$0].selections[$1].brush } }
        set {
            guard let newValue, let (i, j) = selectionPath(layer, selection) else { return }
            layers[i].selections[j].brush = newValue
        }
    }

    /// The smart selection of selection `selection` of the layer with `layer` (nil if there's no
    /// such selection or it isn't one; set: ignored then, and nil ignored): what selecting sets.
    public subscript(selected layer: UUID, selection selection: UUID) -> MaskSelected? {
        get { selectionPath(layer, selection).flatMap { layers[$0].selections[$1].selected } }
        set {
            guard let newValue, let (i, j) = selectionPath(layer, selection) else { return }
            layers[i].selections[j].selected = newValue
        }
    }

    /// Adds a selection on the region's auto mask (a gradient: a new one) to the layer with `id`,
    /// joined by `mode`; not to People (its person and skin go together) nor People's. Returns its id.
    @discardableResult
    public mutating func addSelection(_ region: MaskRegion, mode: MaskSelection.Mode, toLayer id: UUID) -> UUID? {
        guard let i = layerIndex(id: id), !layers[i].kind.isPeople, !region.isPeople || region == .person else { return nil }
        return layers[i].addSelection(region, mode: mode)
    }

    /// Removes a selection from the layer with `id` (not its first, the mask's own).
    public mutating func removeSelection(id selection: UUID, fromLayer id: UUID) {
        if let i = layerIndex(id: id) { layers[i].removeSelection(id: selection) }
    }

    /// How a selection of the layer with `id` (not its first) joins the ones before it.
    public mutating func setSelectionMode(_ mode: MaskSelection.Mode, id selection: UUID, inLayer id: UUID) {
        guard let (i, j) = selectionPath(id, selection), j > 0 else { return }
        layers[i].selections[j].mode = mode
    }

    /// Inverts a selection of the layer with `id`, or back (its first: as `toggleInverted`).
    public mutating func toggleSelectionInverted(id selection: UUID, inLayer id: UUID) {
        guard let (i, j) = selectionPath(id, selection) else { return }
        if j == 0 { return toggleInverted(id: id) }
        layers[i].selections[j].inverted.toggle()
    }

    /// Inverts the layer with `id`, or back. Not People's: its person and skin go together, and
    /// skin warmth on everything but the skin isn't a People edit.
    public mutating func toggleInverted(id: UUID) {
        if let i = layerIndex(id: id), !layers[i].kind.isPeople { layers[i].inverted.toggle() }
    }

    /// Names the layer with `id`; blank goes back to its mask's own name.
    public mutating func renameLayer(id: UUID, to name: String) {
        guard let i = layerIndex(id: id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        layers[i].name = trimmed.isEmpty ? nil : trimmed
    }

    /// Deletes an item: its layers, and People's Face Enhance with them.
    public mutating func removeMaskItem(_ item: MaskItem) {
        removeLayer(id: item.id)
        if item.isPeople { resetMaskItem(item) }
    }

    /// The Masks tool's +: a new layer on the region's mask, on top of the rest (People: its
    /// person and skin, or the People there is). Returns its id.
    @discardableResult
    public mutating func addMaskItem(_ region: MaskRegion) -> UUID {
        if region.isPeople, let i = layerIndex(.person) { return layers[i].id }
        let layer = fresh(region.isPeople ? .person : region)
        layers.append(layer)
        if region.isPeople, layerIndex(.skin) == nil { layers.append(fresh(.skin)) }
        return layer.id
    }

    /// The index of the layer with `id`.
    public func layerIndex(id: UUID) -> Int? { layers.firstIndex { $0.id == id } }

    /// A copy of the layer straight after it, on a new id (not People: there's one). Returns the
    /// copy's id.
    @discardableResult
    public mutating func duplicateLayer(id: UUID) -> UUID? {
        guard let i = layerIndex(id: id), !layers[i].kind.isPeople else { return nil }
        let copy = layers[i].copied(id: UUID())
        layers.insert(copy, at: i + 1)
        return copy.id
    }

    /// The item's adjustments back to none (People: and Face Enhance); the layers stay.
    public mutating func resetMaskItem(_ item: MaskItem) {
        for layer in item.layers {
            guard let i = layerIndex(id: layer.id) else { continue }
            layers[i].adjustments = MaskAdjustments()
            for j in layers[i].selections.indices { layers[i].selections[j].steps = MaskSteps() }
        }
        // People's Reset (and delete): Face Enhance and everyone's own values with it.
        if item.isPeople { clearFaceEnhance(); portraitPeople = [] }
    }
}

extension EditMasks {
    /// What the Masks tool's + offers, in its order (`MaskRegion.toolOrder`): People (when a
    /// person was found), the Subject and Background, and the scene regions found. Not Portrait's
    /// person and skin (docs/PORTRAIT-PLAN.md).
    public var addableRegions: [MaskRegion] {
        MaskRegion.toolOrder.filter { region in
            switch region {
            case .person: return false
            // The person mask: not on faces alone.
            case .people: return hasPersonMask
            case .subject, .background: return subject != nil
            default: return region.sceneGroup != nil && has(region)
            }
        }
    }

    /// Whether the item's mask was found in this photo (People: or a face).
    public func has(_ item: MaskItem) -> Bool {
        item.isPeople ? hasPeople : has(item.main.kind)
    }

    /// What the Masks tool says of an item: what it covers (People: the person's and skin's share
    /// and the faces), that it isn't in this photo, or that the scene model failed.
    public func summary(of item: MaskItem) -> String {
        if sceneError != nil, item.main.kind.sceneGroup != nil {
            return "Sky, greenery and other scene masks failed on this photo"
        }
        guard item.isAvailable(in: self) else { return "Not in this photo" }
        if item.main.isCombined {
            return "\(item.main.selections.count) selections"
        }
        if item.main.isDrawn {
            return item.main.kind == .selected ? "selected by hand" : "drawn by hand"
        }
        guard item.isPeople else { return "\(Self.percent(coverage(item.main))) of photo" }
        var parts: [String] = []
        if people != nil {
            parts.append("\(Self.percent(coverage(item.main))) of photo")
            parts.append("skin \(Self.percent(coverage(.skin)))")
        }
        if let n = faces?.faces.count, n > 0 { parts.append("\(n) face\(n == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    /// An item's share of the photo, as the Masks list shows it.
    public func coverageText(of item: MaskItem) -> String {
        guard item.isAvailable(in: self) else { return "—" }
        return coverage(item.main).map { Self.percent($0) } ?? ""
    }

    static func percent(_ v: Double?) -> String {
        let v = v ?? 0
        return v < 0.01 ? "<1%" : "\(Int((v * 100).rounded()))%"
    }
}

/// Show Mask (both editors): an item's layers tinted over the picture, everything outside them
/// dimmed so what they cover stands out whatever its colour; straight over the picture before
/// geometry. Inside, the picture goes grey and takes the layer's colour (multiplied), so the
/// colour shows as strongly on a bright or like-coloured area (a pale or warm sky) as elsewhere,
/// the detail still there. People adds each face's parts on top.
public struct MaskOverlay: Equatable, Sendable {
    public var layers: [Mask]
    public var faces: Bool
    /// A removal being marked (`RemovalDraft`): red, nothing dimmed round it.
    public var removing = false
    /// A removal selected in the Remove tool's list: its area's edge as a line, so its fill shows
    /// through (nothing tinted or dimmed).
    public var outlining = false
    /// Show Blur Map (the Detail tool's Lens Blur): what's out of focus, not a mask
    /// (`LensBlur.blurMapTint`).
    public var showsBlurMap = false

    /// Portrait's one person (a face's index): only their share of what's shown (`PeopleSplit`).
    public var person: Int?

    /// While a brush paints the mask: its colour at `paintingStrength`, as much as the mask is
    /// there, over the photo as it is (nothing dimmed, no grey), so what's painted over stays
    /// readable and a feathered edge shows as the fade it is.
    public var painting = false

    /// What Portrait found (its eye): the person and their skin tinted, and each face's parts.
    public static let portrait = MaskOverlay(layers: [Mask(.person), Mask(.skin)], faces: true)

    /// Portrait's eye with one person selected (nil: everyone, `portrait`): their person, skin and
    /// face parts only.
    public static func portrait(person: Int?) -> MaskOverlay {
        var o = portrait
        o.person = person
        return o
    }

    /// The blur already there, as Lens Blur reads it.
    public static let blurMap: MaskOverlay = { var o = MaskOverlay(layers: [], faces: false); o.showsBlurMap = true; return o }()

    private init(layers: [Mask], faces: Bool) {
        (self.layers, self.faces) = (layers, faces)
    }

    public init(_ item: MaskItem) {
        layers = item.layers
        faces = item.isPeople
    }

    init(removing layer: Mask) {
        (layers, faces, removing) = ([layer], false, true)
    }

    /// A removal's area outlined (`outlining`).
    public init(outlining removal: Removal) {
        (layers, faces, outlining) = ([Mask(MaskSelection(id: removal.id, source: .brush(MaskBrush(file: removal.area))))], false, true)
    }

    /// A removal's red.
    static let removalTint = (red: 1.0, green: 0.12, blue: 0.08)

    public func tint(_ masks: EditMasks, guide: CIImage) -> CIImage? {
        if showsBlurMap { return LensBlur.blurMapTint(masks: masks, guide: guide) }
        let resolver = EditRenderer.MaskResolver(masks: masks, guide: guide)
        let extent = guide.extent
        // One person's: everything × their share (the parts' tints, premultiplied, too).
        let share = person.flatMap { masks.split?.share(of: [$0]) }
            .map { EditRenderer.heldEnlarged($0, guide: guide).applyingFilter("CIColorClamp") }
        func theirs(_ image: CIImage) -> CIImage {
            guard let share else { return image }
            return image.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: share]).cropped(to: extent)
        }
        let found = layers.compactMap { layer in resolver.mask(layer).map { (layer.region, theirs($0)) } }
        if outlining { return Self.outline(found.map(\.1), extent: extent) }
        if painting {
            let colours = found.map { region, mask -> CIImage in
                let c = region.tint
                let alpha = EditRenderer.maskOverlay(mask, red: 1, green: 1, blue: 1, alpha: Self.paintingStrength)
                return CIImage(color: CIColor(red: c.red, green: c.green, blue: c.blue)).cropped(to: extent)
                    .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: alpha])
            }
            guard let first = colours.first else { return nil }
            return colours.dropFirst().reduce(first) { $1.composited(over: $0) }.cropped(to: extent)
        }
        // Each layer's colour where it is, at `strength`, stacked in order; then multiplied by the
        // picture in grey (lifted, so dark areas still take it) in one pass, however many layers.
        let colours = found.map { region, mask -> CIImage in
            let c = removing ? Self.removalTint : region.tint
            let alpha = EditRenderer.maskOverlay(mask, red: 1, green: 1, blue: 1, alpha: Self.strength)
            return CIImage(color: CIColor(red: c.red, green: c.green, blue: c.blue)).cropped(to: extent)
                .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: alpha])
        }
        var tints: [CIImage] = []
        if let first = colours.first {
            let stack = colours.dropFirst().reduce(first) { $1.composited(over: $0) }.cropped(to: extent)
            let grey = guide
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0, kCIInputBrightnessKey: -0.15, kCIInputContrastKey: 0.8])
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.6])
            // The stack's colour made opaque, times the grey; then only as much as the stack is there.
            let opaque = stack.unpremultiplyingAlpha().applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            tints.append(opaque.applyingFilter("CIMultiplyBlendMode", parameters: [kCIInputBackgroundImageKey: grey])
                .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: stack]))
        }
        // People can have faces with no person or skin mask: their parts still show (undimmed).
        if faces, let parts = masks.faces?.overlay(over: extent) {
            // The parts' tint is clear round them: faded by the share, not multiplied (which
            // would fill the clear with the share).
            tints.append(share.map {
                parts.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage.clear.cropped(to: extent), kCIInputMaskImageKey: $0,
                ]).cropped(to: extent)
            } ?? parts)
        }
        var below: CIImage?
        if !removing, let first = found.first?.1 {
            let union = found.dropFirst().reduce(first) {
                $0.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $1.1])
            }
            .composited(over: CIImage(color: .black).cropped(to: extent))
            // Black at `outsideDim` where the masks are empty, clear where they're full.
            below = EditRenderer.maskOverlay(union.applyingFilter("CIColorInvert"), red: 0, green: 0, blue: 0,
                                             alpha: Self.outsideDim).cropped(to: extent)
        }
        return tints.reduce(below) { below, layer in below.map { layer.composited(over: $0) } ?? layer }
    }

    /// The masks' edges: a white line just outside each, on a darker halo so it shows on light
    /// and dark alike. Its width follows the picture's size, so it's the same on screen.
    private static func outline(_ masks: [CIImage], extent: CGRect) -> CIImage? {
        let r = max(1.5, max(extent.width, extent.height) / 600)
        // What the mask grows into, made hard-edged (a feathered area's edge as a line too).
        func ring(_ grown: CIImage, _ mask: CIImage) -> CIImage {
            EditRenderer.channelMatrix(grown.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: mask]),
                                       scale: SIMD3(4, 0, 0))
                .applyingFilter("CIColorClamp")
        }
        let lines = masks.map { mask in
            // The halo's growth from the line's (r, then 1.5r more: 2.5r), not from the mask again.
            let line = EditRenderer.morphed(mask, by: r), halo = EditRenderer.morphed(line, by: r * 1.5)
            return EditRenderer.maskOverlay(ring(line, mask), red: 1, green: 1, blue: 1, alpha: 1)
                .composited(over: EditRenderer.maskOverlay(ring(halo, mask), red: 0, green: 0, blue: 0, alpha: 0.55))
        }
        guard let first = lines.first else { return nil }
        return lines.dropFirst().reduce(first) { $1.composited(over: $0) }.cropped(to: extent)
    }

    /// How dark Show Mask makes the picture outside the mask, and how much of the tint shows
    /// inside it.
    public static let outsideDim = 0.6, strength = 0.8
    /// How much of the mask's colour shows where it's full while painting (`painting`).
    public static let paintingStrength = 0.5
}

extension MaskRegion {
    /// The SF Symbol for its item.
    public var systemImage: String {
        switch self {
        case .person, .skin, .people: return "person.2"
        case .subject: return "viewfinder"
        case .background: return "person.and.background.dotted"
        case .sky: return "cloud.sun"
        case .mountains: return "mountain.2"
        case .greenery: return "leaf"
        case .water: return "drop"
        case .buildings: return "building.2"
        case .ground: return "road.lanes"
        case .flowers: return "camera.macro"
        case .walls: return "square.split.bottomrightquarter"
        case .windows: return "window.casement"
        case .vehicles: return "car"
        case .animals: return "pawprint"
        case .linearGradient: return "square.tophalf.filled"
        case .radialGradient: return "circle.dashed"
        case .brush: return "paintbrush.pointed"
        case .selected: return "wand.and.rays"
        }
    }

    /// Show Mask colour: saturated, and far from what the region usually holds, so it shows
    /// against it (greenery magenta, sky and water orange, ground and buildings cyan). People
    /// are yellow with their skin blue, so the two read apart.
    public var tint: (red: Double, green: Double, blue: Double) {
        switch self {
        case .person, .people: return (1, 0.85, 0.1)
        case .skin: return (0.25, 0.5, 1)
        case .subject: return (1, 0.25, 0.4)
        case .background: return (0.25, 0.55, 1)
        case .sky: return (1, 0.5, 0.05)
        case .mountains: return (1, 0.85, 0.1)
        case .greenery: return (1, 0.15, 0.75)
        case .flowers: return (0.15, 1, 0.45)
        case .water: return (1, 0.45, 0.05)
        case .buildings: return (0.1, 0.9, 1)
        case .walls: return (0.35, 0.45, 1)
        case .windows: return (1, 0.25, 0.25)
        case .ground: return (0.1, 0.85, 1)
        case .vehicles: return (0.65, 1, 0.1)
        case .animals: return (1, 0.2, 0.9)
        case .linearGradient, .radialGradient, .brush, .selected: return (0.6, 0.35, 1)
        }
    }
}

extension MaskRegion {
    /// The Masks tool's order, in both editors (owner, Dec 7): People, Subject, Background, Sky,
    /// Windows, Mountains, Water, Greenery, Ground, then the rest. Skin goes with People.
    public static let toolOrder: [MaskRegion] = {
        let first: [MaskRegion] = [.person, .people, .subject, .background, .sky, .windows, .mountains, .water, .greenery, .ground]
        return first + allCases.filter { !first.contains($0) && $0 != .skin }
    }()

    /// The region's place in `toolOrder` (skin: People's).
    var toolRank: Int { Self.toolOrder.firstIndex(of: self == .skin ? .person : self) ?? Self.toolOrder.count }
}
