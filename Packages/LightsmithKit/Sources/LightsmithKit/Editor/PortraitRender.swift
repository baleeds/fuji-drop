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
        let shares: PeopleSplit
        /// All's People and Skin layers (`EditSettings.layerIndex`).
        let personLayer: UUID?, skinLayer: UUID?
        let settings: EditSettings
        /// The clamped share of each set of faces asked for, made once a render.
        private let weights = Weights()

        /// Nil when no one with values of their own is found in these masks (or they have no split).
        init?(settings s: EditSettings, masks: EditMasks, guide: CIImage) {
            guard !s.portraitPeople.isEmpty, let faces = masks.faces, let split = masks.split, let people = masks.people,
                  split.shares.count == faces.faces.count else { return nil }
            let matched = s.portraitPeople(on: faces.faces, in: people.person.extent.size).filter { !$0.value.values.isEmpty }
            guard !matched.isEmpty else { return nil }
            self.people = matched.mapValues(\.values)
            // The shares are smooth: enlarged plainly.
            shares = PeopleSplit(shares: split.shares.map { heldEnlarged($0, guide: guide) })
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
            guard let share = weights.share(of: faces, in: shares) else { return mask }
            let weight = c.faces == nil ? share.applyingFilter("CIColorInvert") : share
            return mask.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: weight])
                .cropped(to: mask.extent)
        }

        /// The active `layers` whose adjustments `uses`, with their masks, for a pass reading
        /// `sliders`: All's People or Skin layer once per class (a copy with the class's values, in
        /// its mask); any other as it is.
        func passes(_ layers: [Mask], resolver: MaskResolver, sliders: [MaskSlider],
                    uses: (EditSettings.MaskAdjustments) -> Bool) -> [(mask: CIImage, layer: Mask)] {
            layers.flatMap { layer -> [(mask: CIImage, layer: Mask)] in
                let region: MaskRegion? = layer.id == personLayer ? .person : layer.id == skinLayer ? .skin : nil
                let all = region.map { r in self.classes(sliders.compactMap { PortraitControl(r, $0) }) } ?? []
                guard all.count > 1 else {
                    guard uses(layer.adjustments), let mask = resolver.mask(layer) else { return [] }
                    return [(mask, layer)]
                }
                let copies = all.map { c -> (Class, Mask) in
                    var copy = layer
                    for (control, value) in c.values { copy.adjustments[keyPath: control.layer!.slider.keyPath] = value }
                    return (c, copy)
                }.filter { uses($0.1.adjustments) }
                guard !copies.isEmpty, let mask = resolver.mask(layer) else { return [] }
                return copies.map { (self.mask(mask, for: $0.0, in: all), $0.1) }
            }
        }

        /// The memo behind `mask`: each set of faces' summed share, clamped, built once.
        private final class Weights: @unchecked Sendable {
            private let lock = NSLock()
            private var made: [IndexSet: CIImage] = [:]

            func share(of faces: IndexSet, in split: PeopleSplit) -> CIImage? {
                lock.withLock {
                    if let made = made[faces] { return made }
                    let share = split.share(of: faces)?.applyingFilter("CIColorClamp")
                    made[faces] = share
                    return share
                }
            }
        }
    }

    /// Each pass's layer adjusted by `adjust` and blended over the running result by its mask.
    static func maskAdjust(_ image: CIImage, passes: [(mask: CIImage, layer: Mask)],
                           adjust: (CIImage, EditSettings.MaskAdjustments) -> CIImage) -> CIImage {
        passes.reduce(image) { out, pass in blend(adjust(out, pass.layer.adjustments), over: out, mask: pass.mask) }
    }
}
