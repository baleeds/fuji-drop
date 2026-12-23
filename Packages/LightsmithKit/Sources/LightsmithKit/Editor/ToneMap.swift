import CoreImage
import Foundation

/// Show Tone Map (the Light tool, Dec 21): what Shadows and Highlights are doing to the photo,
/// drawn over it (`MaskOverlay.toneMap`, `PhotoEngine.renderOverlay`).
public enum ToneMapView: Hashable, Sendable {
    /// How far each pixel moved, in stops: blue darkened, orange brightened (`AreaTone.change`),
    /// by the area grid's part, the tone curve's, or both.
    case change(Part)
    /// The areas the grid sees, each at the brightness the picture will give it, the dark and
    /// bright zones tinted (`AreaTone.areaMap`).
    case areas

    public enum Part: String, CaseIterable, Sendable {
        case both, area, curve
    }
}

extension EditRenderer {
    /// `view` for `s` over `decoded` (made with `decodedWith`, the preview's), in the decode's
    /// place before geometry, as `MaskOverlay.tint` gives its tints. `guide`: `maskGuide`'s, for
    /// the masks and the base layer. Nil without the bundled stocks.
    static func toneMap(_ view: ToneMapView, decoded: CIImage, decodedWith: EditSettings, settings s: EditSettings,
                        analysis: EditAnalysis?, masks: EditMasks, guide: CIImage, source: Source) -> CIImage? {
        let refined = refinedStock(s)
        guard let stock = refined?.baseStock ?? StockLibrary.stock(s.stock) ?? StockLibrary.standard else { return nil }
        let light = approximate(decoded, decodedWith: decodedWith, as: s, source: source)
        let base = analysis.map { heldUpsample($0.base, guide: guide, precise: true) }
        switch view {
        case .areas:
            let shift = analysis.map { (s.baseExposure + s.exposure) - ($0.decodedWith.baseExposure + $0.decodedWith.exposure) } ?? 0
            // Without the area grid (an older edit), the areas with nothing on them.
            let (shadows, highlights) = s.areaTone
                ? (s.shadows * s.effectiveShadowsLocal, s.highlights * s.effectiveHighlightsLocal) : (0, 0)
            return AreaTone.areaMap(light, shadows: shadows, highlights: highlights,
                                    picture: areaPicture(s, stock: stock, refined: refined),
                                    levels: analysis?.areaLevels, guide: base, shift: shift)
        case .change(let part):
            let after = shadowsHighlights(light, settings: s, analysis: analysis, base: base, stock: stock, refined: refined,
                                          area: part != .curve, curve: part != .area) {
                MaskResolver(masks: masks, guide: guide)
            }
            return AreaTone.change(from: light, to: after)
        }
    }
}
