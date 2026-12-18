import LightsmithKit

/// Reset and the dots in an editor's model (docs/EDIT-RULES-PLAN.md), the same on both: what's
/// shown maps to a scope (`shownScope`), Reset resets it, and a dot is its scope adjusted
/// (`EditSettings.isAdjusted`). The tabs' and pages' dots are found once per change
/// (`changes`), not on every redraw, and not mid-drag.
@MainActor
protocol EditResetting: AnyObject {
    var settings: EditSettings { get set }
    /// A new edit of this photo: what Reset puts back.
    var fresh: EditSettings { get }
    var dragging: Bool { get }
    /// What Reset covers now: the tab, the Color page, the selected mask, the selected person.
    var shownScope: EditScope { get }
    /// The tabs' and Color pages' dots (`refreshChanges`).
    var changes: EditChanges { get set }
    /// After a Reset: whether it changed the frame (crop, straighten, rotation), for the crop's
    /// aspect.
    func didReset(geometryChanged: Bool)
}

extension EditResetting {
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

    /// Whether the Reset button would change anything.
    var canReset: Bool { isAdjusted(shownScope) }

    /// What the Reset button names: the tool, the Color page, the selected mask, or the person.
    var resetName: String { shownScope.title(in: settings) }

    /// The Reset button: what's shown back to a new edit's.
    func resetTool() {
        let before = settings
        settings.reset(shownScope, fresh: fresh)
        didReset(geometryChanged: settings.differs(in: .geometry, from: before))
    }
}

extension EditScope {
    /// Its name on the Reset button.
    func title(in s: EditSettings) -> String {
        switch self {
        case .tool(let tool): return tool.rawValue
        case .color(let page): return page.rawValue
        case .mask(let id), .maskSliders(let id, _), .maskColor(let id, _):
            return s.maskItems.first { $0.layers.contains { $0.id == id } }?.title ?? EditTool.masks.rawValue
        case .portrait(let person): return person == nil ? EditTool.portrait.rawValue : "Person"
        case .portraitLayer, .portraitControls: return EditTool.portrait.rawValue
        }
    }
}
