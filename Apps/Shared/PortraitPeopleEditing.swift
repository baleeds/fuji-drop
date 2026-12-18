import CoreGraphics
import LightsmithKit

/// Portrait's people in an editor's model (docs/PER-PERSON-PLAN.md), the same on both: the
/// faces in the strip, the person selected, where the picture zooms and what Reset covers. Each
/// model keeps its own `portraitPerson` (published) and says what it shows.
@MainActor
protocol PortraitPeopleEditing: AnyObject {
    var settings: EditSettings { get set }
    /// The selected face's index in the masks' faces (largest first); nil: All.
    var portraitPerson: Int? { get }
    /// The masks found, if they are.
    var portraitMasks: EditMasks? { get }
    /// The photo's size, once it's read.
    var portraitSourceSize: CGSize? { get }
    /// Portrait is the tool shown (no frame tool over it): its person's zoom is on.
    var portraitShown: Bool { get }
    /// People couldn't be told apart in these masks (`PhotoReading.measuringSplit` gave none): no
    /// one's own values, All alone.
    var portraitSplitFailed: Bool { get }
}

extension PortraitPeopleEditing {
    /// The faces in the strip: those shown, largest first, with their people.
    var portraitFaces: [PortraitFace] {
        guard !portraitSplitFailed, let size = portraitSourceSize else { return [] }
        return settings.portraitFaces(found: portraitMasks, source: size)
    }

    /// The selected person's face, in `faces` (the strip's) while it shows.
    func portraitSelected(in faces: [PortraitFace]) -> PortraitFace? {
        portraitPerson.flatMap { i in faces.first { $0.index == i } }
    }
    var portraitSelected: PortraitFace? { portraitSelected(in: portraitFaces) }

    /// Where the picture zooms for Portrait: the selected person's face while Portrait shows; nil
    /// otherwise (back to fit).
    var portraitZoom: CGRect? { portraitShown ? portraitSelected?.square : nil }

    /// Whether a person's sliders can move: their share of the people is measured.
    var portraitSplitReady: Bool { portraitMasks?.split != nil }

    /// Reset's name in Portrait: the person's while one is selected.
    var portraitResetName: String { portraitSelected == nil ? "Portrait" : "Person" }

    /// The strip's menu (long press, right click): face `index`'s person follows All again on
    /// every slider.
    func resetPortraitPerson(_ index: Int) {
        guard let face = portraitFaces.first(where: { $0.index == index }) else { return }
        settings.resetPortrait(person: face.key)
    }

    /// `s` with Portrait's Reset: a person selected, their own values only (they follow All
    /// again); else All's and everyone's.
    func resettingPortrait(_ s: EditSettings) -> EditSettings {
        var s = s
        if let person = portraitSelected?.key { s.resetPortrait(person: person) } else { s.resetPortrait() }
        return s
    }
}

/// The 100 % zoom both editors use: one finished-picture pixel to each screen pixel, as a scale
/// over a picture `fitted` (points) in the view; at least fit.
func fullZoom(finished: CGSize, fitted: CGSize, displayScale: CGFloat) -> CGFloat {
    max(max(finished.width, finished.height) / displayScale / max(fitted.width, fitted.height, 1), 1)
}
