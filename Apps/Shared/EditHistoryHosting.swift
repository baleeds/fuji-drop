import LightsmithKit

/// Undo in an editor's model (docs/EDIT-RULES-PLAN.md), the same on both: the kit's
/// `EditHistory`, committed after a click or a drag's end, with the whole edit set at once
/// (opening, undo, another device's) never a step of its own. The Mac shows undo and redo; the
/// iPhone (R5) keeps the history without buttons for now.
@MainActor
protocol EditHistoryHosting: EditResetting {
    var history: EditHistory { get set }
    /// The edit the photo opened with: Undo Changes goes back to it.
    var opened: EditSnapshot { get set }
    /// The whole edit being set at once (`setEdit`): the `settings` didSet makes no step.
    var replacing: EditReplacing? { get set }
    /// Steps can be made: the photo is open.
    var canStep: Bool { get }
    /// What a new whole edit needs once set (masks found, say).
    func editReplaced(_ s: EditSnapshot)
    /// Before any step is made or undone: a stroke under way ends (it's never half in a step).
    func willStep()
}

/// The whole edit being set at once, written (`saved`) or not.
enum EditReplacing { case saved, unsaved }

extension EditHistoryHosting {
    func willStep() {}

    /// The edit as it is now, with its Auto baseline: what a step holds.
    var currentEdit: EditSnapshot { EditSnapshot(settings: settings, auto: autoBaseline) }

    /// Whether a change to `settings` makes a step now (its didSet): not mid-drag (the drag's end
    /// does) and not while the whole edit is set.
    var commitsOnChange: Bool { !dragging && replacing == nil }

    /// The edit as it is now made a step (after a click, a drag's end).
    func commit() {
        guard canStep else { return }
        history.commit(currentEdit)
    }

    /// Sets the whole edit, `s`, not as a step, saved if `saves`; then whatever it needs.
    func setEdit(_ s: EditSnapshot, saves: Bool) {
        replacing = saves ? .saved : .unsaved
        autoBaseline = s.auto
        settings = s.settings
        replacing = nil
        syncAspect()
        editReplaced(s)
    }

    /// The whole edit replaced at once, no step (opening, another device's edit).
    func replaceEdit(_ s: EditSnapshot, saves: Bool) {
        history.replace(with: s)
        setEdit(s, saves: saves)
    }

    /// One step to `s` (Auto, a recipe from the library, Undo Changes): what's changed since the
    /// last step is a step first.
    func step(to s: EditSnapshot, kind: EditStepKind, saves: Bool) {
        willStep()
        commit()
        guard canStep, s != currentEdit else { return }
        setEdit(s, saves: saves)
        history.commit(s, kind: kind)
    }

    var canUndoEdit: Bool { canStep && history.canUndo(currentEdit) }
    var canRedoEdit: Bool { history.canRedo }

    func undoEdit() {
        willStep()
        guard canStep, let s = history.undo(from: currentEdit) else { return }
        setEdit(s, saves: true)
    }

    func redoEdit() {
        willStep()
        guard canStep, let s = history.redo(from: currentEdit) else { return }
        setEdit(s, saves: true)
    }

    /// Auto's button undoes it: the edit is still what Auto made.
    var canUndoAuto: Bool { history.canUndoAuto(currentEdit) }

    /// Auto's values as one step: the edit and its baseline.
    func applyAuto(_ s: EditSettings) { step(to: EditSnapshot(settings: s, auto: s), kind: .auto, saves: true) }

    /// Undo Changes: back to the edit as it opened, as one step (it can be undone), with a
    /// Reset's feedback (`didReset`).
    func undoChanges() {
        guard currentEdit != opened else { return }
        step(to: opened, kind: .undoChanges, saves: true)
        didReset()
    }
    /// Not mid-drag: the full compare stays off the hot path (and the menu can't be used then).
    var canUndoChanges: Bool { canStep && !dragging && currentEdit != opened }

    /// The photo's masks regenerated: the edits to go back to (its steps, as opened, the Auto
    /// baseline) keep the masks they were made on (`before`, their versions then). What's changed
    /// since the last step is a step first, so it's pinned with the rest.
    func pinMasks(_ before: [String: Int]) {
        commit()
        history.mapStates { $0.pinningMasks(before) }
        opened = opened.map { $0.pinningMasks(before) }
        autoBaseline = autoBaseline?.pinningMasks(before)
    }

    /// A point to come back to: the edit, and its undo and redo, as they are.
    func checkpoint() -> EditHistory { history.checkpoint(currentEdit) }

    /// The edit, and its undo and redo, as they were at `checkpoint`, the steps since gone; the
    /// edges refined meanwhile kept (`keepingMattes`).
    func rollBack(to checkpoint: EditHistory) {
        let now = settings
        var s = history.rollBack(to: checkpoint)
        s.settings = s.settings.keepingMattes(of: now)
        replaceEdit(s, saves: true)
    }
}
