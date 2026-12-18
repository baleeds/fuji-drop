import CoreImage
import Foundation

extension EditRenderer {
    /// Portrait's people with values of their own, over one render (docs/PER-PERSON-PLAN.md,
    /// Rendering). Each Portrait pass puts the faces in classes by the values it reads
    /// (`classes`): All's class is everyone whose values there are All's, the people with no face
    /// found too; each other class is one pass with its own values, in its faces' share of the
    /// people (`PeopleSplit`). With no one's own values in a pass, it's one class: today's pass on
    /// today's mask.
    struct PortraitPasses {
        /// Each face (its index in the masks' faces) with values of its own, and those values.
        let people: [Int: [PortraitControl: Double]]
        /// Each face's share of the people, laid over the render.
        let shares: [CIImage]
        let extent: CGRect
        /// All's People and Skin layers (`EditSettings.layerIndex`).
        let personLayer: UUID?, skinLayer: UUID?
        let settings: EditSettings

        /// Nil when no one with values of their own is found in these masks (or they have no split).
        init?(settings s: EditSettings, masks: EditMasks, guide: CIImage) {
            guard !s.portraitPeople.isEmpty, let faces = masks.faces, let split = masks.split, let people = masks.people,
                  split.shares.count == faces.faces.count else { return nil }
            let matched = s.portraitPeople(on: faces.faces, in: people.person.extent.size).filter { !$0.value.values.isEmpty }
            guard !matched.isEmpty else { return nil }
            self.people = matched.mapValues(\.values)
            // The shares are smooth: enlarged plainly.
            shares = split.shares.map { heldEnlarged($0, guide: guide) }
            extent = guide.extent
            personLayer = s.layerIndex(.person).map { s.layers[$0].id }
            skinLayer = s.layerIndex(.skin).map { s.layers[$0].id }
            settings = s
        }

        /// One class of a pass: its faces (nil: All's, everyone not in another class) and their
        /// values of the pass's controls.
        struct Class {
            let faces: IndexSet?
            let values: [PortraitControl: Double]
        }

        /// The faces in classes by their values of `controls`, All's first. One class when no one
        /// has their own there.
        func classes(_ controls: [PortraitControl]) -> [Class] {
            let all = Dictionary(uniqueKeysWithValues: controls.map { ($0, settings.allValue($0)) })
            var groups: [[PortraitControl: Double]: IndexSet] = [:]
            for (face, own) in people {
                let values = all.merging(own.filter { controls.contains($0.key) }) { $1 }
                guard values != all else { continue }
                groups[values, default: []].insert(face)
            }
            // In a fixed order (by their first face), so renders are the same every time.
            let others = groups.map { Class(faces: $0.value, values: $0.key) }.sorted { $0.faces!.first! < $1.faces!.first! }
            return [Class(faces: nil, values: all)] + others
        }

        /// `mask` cut to a class: × its faces' shares, or for All's, × 1 − every other class's.
        /// As it is for All's when there are no others.
        func mask(_ mask: CIImage, for c: Class, in classes: [Class]) -> CIImage {
            let faces: IndexSet = c.faces ?? classes.dropFirst().reduce(into: IndexSet()) { $0.formUnion($1.faces ?? []) }
            guard !faces.isEmpty else { return mask }
            let share = faces.map { shares[$0] }.dropFirst().reduce(shares[faces.first!]) {
                $1.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: $0])
            }
            let weight = c.faces == nil ? share.applyingFilter("CIColorInvert") : share
            return mask.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: weight.applyingFilter("CIColorClamp")])
                .cropped(to: mask.extent)
        }

        /// The Portrait controls a pass reads on a layer, by its region.
        static func controls(_ sliders: [MaskSlider], region: MaskRegion) -> [PortraitControl] {
            sliders.compactMap { PortraitControl(region, $0) }
        }

        /// `layers` with their masks for a pass that reads `sliders`: All's People or Skin layer
        /// once per class (a copy with the class's values, in its mask); any other as it is.
        func passes(_ layers: [Mask], resolver: MaskResolver, sliders: [MaskSlider]) -> [(mask: CIImage, layer: Mask)] {
            layers.flatMap { layer -> [(mask: CIImage, layer: Mask)] in
                guard let mask = resolver.mask(layer) else { return [] }
                let region: MaskRegion? = layer.id == personLayer ? .person : layer.id == skinLayer ? .skin : nil
                guard let region else { return [(mask, layer)] }
                let classes = classes(Self.controls(sliders, region: region))
                guard classes.count > 1 else { return [(mask, layer)] }
                return classes.map { c in
                    var copy = layer
                    for (control, value) in c.values { copy.adjustments[keyPath: control.layer!.slider.keyPath] = value }
                    return (self.mask(mask, for: c, in: classes), copy)
                }
            }
        }
    }

    /// `layers` with their masks for a pass reading `sliders` (`PortraitPasses.passes`; each
    /// layer once without people of their own).
    static func passes(_ layers: [Mask], resolver: MaskResolver, people: PortraitPasses?,
                       sliders: [MaskSlider]) -> [(mask: CIImage, layer: Mask)] {
        if let people { return people.passes(layers, resolver: resolver, sliders: sliders) }
        return layers.compactMap { layer in resolver.mask(layer).map { ($0, layer) } }
    }

    /// Each pass's layer adjusted by `adjust` and blended over the running result by its mask.
    static func maskAdjust(_ image: CIImage, passes: [(mask: CIImage, layer: Mask)],
                           adjust: (CIImage, EditSettings.MaskAdjustments) -> CIImage) -> CIImage {
        passes.reduce(image) { out, pass in blend(adjust(out, pass.layer.adjustments), over: out, mask: pass.mask) }
    }
}
