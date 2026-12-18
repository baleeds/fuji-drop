import CoreGraphics
import Foundation

/// The paste sheet's numbers: what each group of a copied edit holds, as values (Fixed) or as
/// offsets from its Auto (Auto), written as the editor's sliders show them. Both apps' sheets
/// and the preset dialogs show these.
extension CopiedEdit {
    /// One group's line, e.g. "Exposure +0.30 · Highlights -20" or "… on Auto"; "nothing to
    /// paste" when the group holds no change.
    public func summary(_ group: EditSettings.Group, mode: GroupMode) -> String {
        let s = settings, a = auto ?? settings, onAuto = mode == .auto && auto != nil
        var parts: [String] = []
        /// A slider's value (or offset from Auto) when it isn't at `baseline` (a new edit's value;
        /// Auto's offsets are from zero), as the slider shows it.
        func add(_ name: String, _ path: KeyPath<EditSettings, Double>, format: String = "%+.0f", scale: Double = 100,
                 baseline: Double = 0) {
            let v = onAuto ? s[keyPath: path] - a[keyPath: path] : s[keyPath: path]
            guard !Self.isZero(String(format: format, (v - (onAuto ? 0 : baseline)) * scale)) else { return }
            parts.append("\(name) \(String(format: format, v * scale))")
        }
        /// A pair of sliders (Eyes, Hair) as one when its halves are alike, else each.
        func pair(_ name: String, _ first: (String, KeyPath<EditSettings, Double>), _ second: (String, KeyPath<EditSettings, Double>)) {
            if s[keyPath: first.1] == s[keyPath: second.1], a[keyPath: first.1] == a[keyPath: second.1] { return add(name, first.1) }
            add(first.0, first.1)
            add(second.0, second.1)
        }
        switch group {
        case .look:
            let name = StockChoice(s).name ?? "Neutral"
            let amount = s.look == nil ? s.stockAmount : s.lookAmount
            parts.append(amount < 0.995 ? "\(name) \(Int((amount * 100).rounded())) %" : name)
            add("Grain", \.grain, format: "%.0f")
            add("Halation", \.halation, format: "%.0f")
            add("Vignette", \.vignette)
            return parts.joined(separator: " · ")
        case .light:
            add("Exposure", \.exposure, format: "%+.2f", scale: 1)
            add("Contrast", \.contrast)
            add("Highlights", \.highlights)
            add("Shadows", \.shadows)
            add("Whites", \.whites)
            add("Blacks", \.blacks)
            add("Dehaze", \.dehaze)
        case .whiteBalance:
            return whiteBalanceSummary(onAuto: onAuto)
        case .colour:
            add("Vibrance", \.vibrance)
            add("Saturation", \.saturation)
            add("Soften", \.soften, format: "%.0f", baseline: EditSettings.defaultSoften)
            if s.colorGrading != ColorGrading() { parts.append("Color Grading") }
            if s.colorStudio != ColorStudio() { parts.append("Color Editor") }
        case .faces:
            // By Face Enhance's own names (`PortraitControl.faceSlider`).
            func addFace(_ c: PortraitControl) { if let f = c.faceSlider { add(f.title, f.field) } }
            func pairFaces(_ name: String, _ first: PortraitControl, _ second: PortraitControl) {
                guard let f = first.faceSlider, let g = second.faceSlider else { return }
                pair(name, (f.title, f.field), (g.title, g.field))
            }
            addFace(.faceSkin)
            addFace(.faceBlemishes)
            pairFaces("Eyes", .faceEyeWhites, .faceIris)
            addFace(.faceTeeth)
            addFace(.faceLips)
            pairFaces("Hair", .faceHairDefinition, .faceHairColor)
            addFace(.faceBrowShadow)
            addFace(.faceUnderEyes)
            return (parts + layerParts(group)).joined(separator: " · ").nonEmpty ?? "nothing to paste"
        case .regions:
            let plain = Set(MaskRegion.found.compactMap { s.layerIndex($0) })
            // As the paste takes them with gradients on: gradients and combined regions, never
            // Portrait's.
            let custom = s.layers.indices.filter { i in
                !plain.contains(i) && s.layers[i].selections.allSatisfy { $0.gradient != nil || $0.autoMask.map { !$0.kind.isPeople } ?? false }
            }.count
            parts = layerParts(group) + (custom == 0 ? [] : [custom == 1 ? "1 gradient" : "\(custom) gradients"])
            return parts.joined(separator: " · ").nonEmpty ?? "nothing to paste"
        case .detail:
            add("Texture", \.texture)
            add("Clarity", \.clarity)
            add("Sharpening", \.sharpening)
            add("Lens Blur", \.lensBlur)
        case .geometry:
            if mode == .auto { return "each photo's own Auto upright" }
            let c = s.crop.clamped
            if !c.isFull {
                let ratio = size.flatMap { $0.width > 0 && $0.height > 0 ? c.width * $0.width / (c.height * $0.height) : nil }
                    .map { s.rotation % 2 == 0 ? $0 : 1 / $0 }  // as it shows, turned
                parts.append(ratio.map { "\(Self.aspect($0)) crop" } ?? "crop")
            }
            add("Straighten", \.shownStraighten, format: "%+.1f°", scale: 1)
            add("Vertical", \.shownVertical, format: "%+.1f°", scale: 1)
            add("Horizontal", \.shownHorizontal, format: "%+.1f°", scale: 1)
            if s.rotation != 0 { parts.append("turned \(s.rotation * 90)°") }
            if s.mirrored { parts.append("flipped") }
        }
        guard !parts.isEmpty else { return onAuto ? "as Auto" : "nothing to paste" }
        return parts.joined(separator: " · ") + (onAuto ? " on Auto" : "")
    }

    /// `group`'s region layers by name, and those Auto made that the edit deleted.
    private func layerParts(_ group: EditSettings.Group) -> [String] {
        let s = settings
        var parts: [String] = []
        let regions = group.regions.filter { s.layerIndex($0) != nil }.map(\.title)
        if !regions.isEmpty { parts.append(regions.joined(separator: ", ")) }
        let removed = group.regions.filter { region in
            guard let auto, let i = auto.layerIndex(region) else { return false }
            return !s.layers.contains { $0.id == auto.layers[i].id }
        }
        if !removed.isEmpty { parts.append("removes \(removed.map(\.title).joined(separator: ", "))") }
        return parts
    }

    /// Kelvin to the nearest 50 and Tint from as shot, as the sliders show them; on Auto, the
    /// difference in mireds, as the paste shifts it.
    private func whiteBalanceSummary(onAuto: Bool) -> String {
        let s = settings
        let kelvin = { (t: Double?) in t ?? self.asShot?.kelvin }
        /// The Tint slider's position (from as shot); the stored tint when the as shot isn't known.
        let tint = { (t: Double?) in t.map { t in self.asShot.map { t - $0.tint } ?? t } ?? 0 }
        guard onAuto, let a = auto else {
            guard let k = s.temperature else { return "as shot" }
            let t = String(format: "%+.0f", tint(s.tint))
            return EditRenderer.Source.kelvinLabel(k) + (Self.isZero(t) ? "" : " · Tint \(t)")
        }
        var parts: [String] = []
        if let sk = kelvin(s.temperature), let ak = kelvin(a.temperature) {
            let mireds = 1e6 / ak - 1e6 / sk
            if abs(mireds) >= 0.5 { parts.append("\(Int(abs(mireds).rounded())) mireds \(mireds > 0 ? "warmer" : "cooler")") }
        } else if s.temperature != a.temperature {
            parts.append("warmer or cooler")
        }
        let t = String(format: "%+.0f", (s.tint ?? asShot?.tint ?? 0) - (a.tint ?? asShot?.tint ?? 0))
        if !Self.isZero(t) { parts.append("Tint \(t)") }
        return parts.isEmpty ? "as Auto" : parts.joined(separator: " · ") + " than Auto"
    }

    /// Whether a formatted number ("+0.0°", "-0") reads as zero.
    private static func isZero(_ text: String) -> Bool {
        Double(text.filter { "0123456789.".contains($0) }) == 0
    }

    /// "3:2", "16:9", "1:1", else "1.43:1".
    static func aspect(_ ratio: Double) -> String {
        let r = ratio >= 1 ? ratio : 1 / ratio
        for (w, h) in [(1, 1), (5, 4), (4, 3), (3, 2), (16, 9), (2, 1)] where abs(r - Double(w) / Double(h)) < 0.02 {
            return ratio >= 1 ? "\(w):\(h)" : "\(h):\(w)"
        }
        return ratio >= 1 ? String(format: "%.2f:1", r) : String(format: "1:%.2f", r)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
