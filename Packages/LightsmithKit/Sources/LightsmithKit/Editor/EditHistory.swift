import Foundation

// One undo history for both editors (docs/EDIT-RULES-PLAN.md): whole-edit steps, each knowing
// what made it, with a floor undo stops at and points to come back to. A value: the editor keeps
// one per photo open (the Mac one per variant while it runs).

/// The edit and its Auto baseline: one undoable state, a variant's recipe (`BatchEdit.Recipe`).
public struct EditSnapshot: Equatable, Sendable {
    public var settings: EditSettings
    public var auto: EditSettings?

    public init(settings: EditSettings = EditSettings(), auto: EditSettings? = nil) {
        (self.settings, self.auto) = (settings, auto)
    }

    public init(_ variant: Variant) { self.init(settings: variant.settings, auto: variant.auto) }

    /// Both edits changed alike (pinning masks, say).
    public func map(_ change: (EditSettings) -> EditSettings) -> EditSnapshot {
        EditSnapshot(settings: change(settings), auto: auto.map(change))
    }
}

/// What made a step: Undo Auto is the undo of an `.auto` step; the rest name it (for the Edit
/// menu's "Undo …" later).
public enum EditStepKind: Equatable, Sendable {
    /// A slider, a click, a drag's end.
    case edit
    case auto
    /// A recipe written to the variant from outside the editor (a paste, a preset).
    case fromLibrary
    /// Undo Changes: back to the edit as it opened.
    case undoChanges
    /// Claude's proposal, applied by the owner (the Mac's Claude connection).
    case claude
}

public struct EditHistory: Equatable, Sendable {
    /// The most steps kept: the oldest drop off.
    public static let limit = 200

    /// A step: the edit it goes back (or forward) to, and what made it.
    public struct Step: Equatable, Sendable {
        public let state: EditSnapshot
        public let kind: EditStepKind

        func map(_ change: (EditSettings) -> EditSettings) -> Step { Step(state: state.map(change), kind: kind) }
    }

    /// The edit as of the last step: what undo goes back from, a change since not yet a step.
    public private(set) var committed: EditSnapshot
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    /// The steps undo can't take back (the Refinery's draft, Remove's draw bar).
    private var floor = 0
    private var hasStepAboveFloor: Bool { undoSteps.count > floor }

    public init(_ opened: EditSnapshot = EditSnapshot()) { committed = opened }

    /// The edit as it is now made a step of `kind` (a click, a drag's end, Auto). False when
    /// nothing changed since the last.
    @discardableResult
    public mutating func commit(_ current: EditSnapshot, kind: EditStepKind = .edit) -> Bool {
        guard current != committed else { return false }
        undoSteps.append(Step(state: committed, kind: kind))
        if undoSteps.count > Self.limit {
            undoSteps.removeFirst()
            floor = max(floor - 1, 0)
        }
        redoSteps = []
        committed = current
        return true
    }

    /// The whole edit replaced without a step (opening, another device's edit, a rollback's
    /// edit adjusted).
    public mutating func replace(with s: EditSnapshot) { committed = s }

    /// Whether undo would change the edit: a step above the floor, or a change not yet a step.
    public func canUndo(_ current: EditSnapshot) -> Bool { hasStepAboveFloor || current != committed }
    public var canRedo: Bool { !redoSteps.isEmpty }

    /// One step back from `current` (a change not yet a step becomes one first, so redo comes
    /// back to it): the edit to show, nil at the floor.
    public mutating func undo(from current: EditSnapshot) -> EditSnapshot? {
        commit(current)
        guard hasStepAboveFloor, let step = undoSteps.popLast() else { return nil }
        redoSteps.append(Step(state: committed, kind: step.kind))
        committed = step.state
        return step.state
    }

    /// One step forward again: the edit to show, nil with none.
    public mutating func redo(from current: EditSnapshot) -> EditSnapshot? {
        guard let step = redoSteps.popLast() else { return nil }
        undoSteps.append(Step(state: current, kind: step.kind))
        committed = step.state
        return step.state
    }

    /// Whether the edit is still what the last step's Auto made: Auto's button undoes it.
    public func canUndoAuto(_ current: EditSnapshot) -> Bool {
        // The cheap checks first: this is read on every render.
        undoSteps.last?.kind == .auto && hasStepAboveFloor && current == committed
    }

    /// Undo stops here: at the steps there are now (commit first). The floor before, to put back
    /// (`restoreFloor`) when the scope ends; floors nest.
    @discardableResult
    public mutating func setFloor() -> Int {
        defer { floor = undoSteps.count }
        return floor
    }

    /// A floor `setFloor` returned put back (lower, if old steps dropped off since).
    public mutating func restoreFloor(_ previous: Int) { floor = min(previous, undoSteps.count) }

    /// A point to come back to (`rollBack`): the edit (a change not yet a step made one first),
    /// with its steps.
    public mutating func checkpoint(_ current: EditSnapshot) -> EditHistory {
        commit(current)
        return self
    }

    /// The history as it was at `checkpoint`, the steps since gone: the edit to show.
    public mutating func rollBack(to checkpoint: EditHistory) -> EditSnapshot {
        self = checkpoint
        return committed
    }

    /// Every step's edits changed alike (masks pinned when they're regenerated).
    public mutating func mapStates(_ change: (EditSettings) -> EditSettings) {
        undoSteps = undoSteps.map { $0.map(change) }
        redoSteps = redoSteps.map { $0.map(change) }
        committed = committed.map(change)
    }

    /// The same steps with the photo reopened at `s` (maybe changed on another device since).
    public func reopened(at s: EditSnapshot) -> EditHistory {
        var h = self
        h.committed = s
        h.floor = 0
        return h
    }
}
