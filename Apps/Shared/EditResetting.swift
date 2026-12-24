import LightsmithKit

/// Reset and the dots in an editor's model (docs/EDIT-RULES-PLAN.md), the same on both: what's
/// shown maps to a scope (`resetScope`), Reset resets it, and a dot is its scope adjusted
/// (`EditSettings.isAdjusted`). The tabs' and Color pages' dots are found once per change
/// (`changes`), not mid-drag; the rest are read as they're drawn, cheaply where they redraw with
/// every slider tick.
@MainActor
protocol EditResetting: PortraitPeopleEditing {
    /// A new edit of this photo: what Reset puts back.
    var fresh: EditSettings { get }
    var autoBaseline: EditSettings? { get set }
    var dragging: Bool { get }
    /// The tab, or Crop or Remove while one is on.
    var panelTool: EditTool { get }
    var colorPage: ColorPage { get }
    /// The listed mask the Masks tool shows.
    var selectedItem: MaskItem? { get }
    /// The tabs' and Color pages' dots (`refreshChanges`).
    var changes: EditChanges { get set }
    /// The crop's aspect found again from the edit, after a Reset changed the frame.
    func syncAspect()
    /// After a Reset that changed something: the iPhone's haptic.
    func didReset()
}

extension EditResetting {
    func didReset() {}

    /// The scopes `changes` holds: every tool and every Color page.
    static var dotScopes: [EditScope] { EditTool.allCases.map { .tool($0) } + ColorPage.allCases.map { .color($0) } }

    /// `changes` found again for the edit as it is: after a change that isn't mid-drag, and when
    /// a drag ends.
    func refreshChanges() {
        guard !dragging else { return }
        let found = EditChanges(settings, fresh: fresh, scopes: Self.dotScopes)
        if found != changes { changes = found }
    }

    /// Whether `scope` is changed (its dot): for the dots `changes` doesn't hold (a mask's, a
    /// Portrait section's, a slider's).
    func isAdjusted(_ scope: EditScope) -> Bool { settings.isAdjusted(scope, fresh: fresh) }

    /// What the Reset button covers: the selected mask, the Color page shown, the selected
    /// person, or the whole tool.
    var resetScope: EditScope {
        switch panelTool {
        case .masks: return selectedItem.map { .mask($0.id) } ?? .tool(.masks)
        case .color: return .color(colorPage)
        case .portrait: return portraitSelected.map { .person($0.key) } ?? .tool(.portrait)
        default: return .tool(panelTool)
        }
    }

    /// Whether the Reset button would change anything.
    var canReset: Bool { isAdjusted(resetScope) }

    /// Before for what's shown: the edit as the Reset button would leave it, so it shows just what
    /// this tool, Color page, mask or person does. Nil when that Reset would change nothing.
    var pageBefore: EditSettings? {
        let s = settings.resetting(resetScope, fresh: fresh)
        return s == settings ? nil : s
    }

    /// What the Reset button names: the tool, the Color page, the selected mask, or the person.
    var resetName: String {
        switch resetScope {
        case .color(let page): return page.rawValue
        case .mask: return selectedItem?.title ?? EditTool.masks.rawValue
        case .person: return "Person"
        default: return panelTool.rawValue
        }
    }

    /// The Reset button: what's shown back to a new edit's.
    func resetTool() { reset(resetScope) }

    /// The strip's menu (long press, right click): face `index`'s person follows All again on
    /// every slider.
    func resetPortraitPerson(_ index: Int) {
        guard let face = portraitFaces.first(where: { $0.index == index }) else { return }
        reset(.person(face.key))
    }

    /// Reset to Original: every slider back to a new edit's, Auto's baseline cleared.
    func resetAll() {
        let before = settings
        autoBaseline = nil
        settings = fresh
        finishReset(from: before)
    }

    private func reset(_ scope: EditScope) {
        let before = settings
        settings.reset(scope, fresh: fresh)
        finishReset(from: before)
    }

    private func finishReset(from before: EditSettings) {
        guard settings != before else { return }
        didReset()
        if settings.differs(in: .geometry, from: before) { syncAspect() }
    }
}
