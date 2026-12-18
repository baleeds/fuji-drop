import LightsmithKit

/// Undo in an editor's model (docs/EDIT-RULES-PLAN.md), the same on both: the kit's
/// `EditHistory`, committed after a click or a drag's end, with the whole edit set at once
/// (opening, undo, another device's) never a step of its own. The Mac shows undo and redo; the
/// iPhone keeps the history without buttons for now (Undo Auto and Undo Changes use it).
@MainActor
protocol EditHistoryHosting: EditResetting {
    var history: EditHistory { get set }
    /// Steps can be made: the photo is open.
    var canStep: Bool { get }
    /// Sets the whole edit, `s`, not as a step (the `settings` didSet doesn't commit while it
    /// does), saved if `saves`; then whatever the edit needs (the crop's aspect, masks).
    func setEdit(_ s: EditSnapshot, saves: Bool)
}

extension EditHistoryHosting {
    /// The edit as it is now, with its Auto baseline: what a step holds.
    var currentEdit: EditSnapshot { EditSnapshot(settings: settings, auto: autoBaseline) }

    /// The edit as it is now made a step (after a click, a drag's end): from the `settings`
    /// didSet when not dragging and not setting the whole edit, and when a drag ends.
    func commit(kind: EditStepKind = .edit) {
        guard canStep else { return }
        history.commit(currentEdit, kind: kind)
    }

    /// The whole edit replaced at once, no step (opening, another device's edit).
    func replaceEdit(_ s: EditSnapshot, saves: Bool) {
        history.replace(with: s)
        setEdit(s, saves: saves)
    }

    /// One step to `s` (Auto, a recipe from the library, Undo Changes): what's changed since the
    /// last step is a step first.
    func step(to s: EditSnapshot, kind: EditStepKind, saves: Bool) {
        commit()
        guard canStep, s != currentEdit else { return }
        setEdit(s, saves: saves)
        history.commit(s, kind: kind)
    }

    var canUndoEdit: Bool { canStep && history.canUndo(currentEdit) }
    var canRedoEdit: Bool { history.canRedo }

    func undoEdit() {
        guard canStep, let s = history.undo(from: currentEdit) else { return }
        setEdit(s, saves: true)
    }

    func redoEdit() {
        guard canStep, let s = history.redo(from: currentEdit) else { return }
        setEdit(s, saves: true)
    }

    /// Auto's button undoes it: the edit is still what Auto made.
    var canUndoAuto: Bool { history.canUndoAuto(currentEdit) }

    /// Auto's values as one step: the edit and its baseline.
    func applyAuto(_ s: EditSettings) { step(to: EditSnapshot(settings: s, auto: s), kind: .auto, saves: true) }

    /// Undo Changes: back to the edit as it opened, as one step (it can be undone).
    func undoChanges(to opened: EditSnapshot) { step(to: opened, kind: .undoChanges, saves: true) }

    /// A point to come back to: the edit, and its undo and redo, as they are.
    func checkpoint() -> EditHistory { history.checkpoint(currentEdit) }

    /// The edit, and its undo and redo, as they were at `checkpoint`, the steps since gone;
    /// `adjust` changes the edit put back (the edges refined meanwhile kept).
    func rollBack(to checkpoint: EditHistory, adjust: (EditSettings) -> EditSettings = { $0 }) {
        var s = history.rollBack(to: checkpoint)
        s.settings = adjust(s.settings)
        replaceEdit(s, saves: true)
    }
}
