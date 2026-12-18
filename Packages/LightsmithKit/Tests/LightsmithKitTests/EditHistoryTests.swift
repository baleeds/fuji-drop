import XCTest
@testable import LightsmithKit

/// docs/EDIT-RULES-PLAN.md R3: the editors' undo history.
final class EditHistoryTests: XCTestCase {
    private func edit(_ exposure: Double, auto: Double? = nil) -> EditSnapshot {
        var s = EditSettings()
        s.exposure = exposure
        return EditSnapshot(settings: s, auto: auto.map { var a = EditSettings(); a.exposure = $0; return a })
    }

    /// A drag's many changes are one step (committed at its end); undo and redo walk the steps.
    func testUndoAndRedo() {
        var h = EditHistory(edit(0))
        XCTAssertFalse(h.canUndo(edit(0)))
        // Mid-drag the edit changes without commits; the end is one step.
        XCTAssertTrue(h.commit(edit(0.3)))
        XCTAssertFalse(h.commit(edit(0.3)), "nothing new")
        h.commit(edit(0.6))
        XCTAssertEqual(h.undo(from: edit(0.6)), edit(0.3))
        XCTAssertEqual(h.undo(from: edit(0.3)), edit(0))
        XCTAssertNil(h.undo(from: edit(0)), "the first step")
        XCTAssertEqual(h.redo(from: edit(0)), edit(0.3))
        XCTAssertEqual(h.redo(from: edit(0.3)), edit(0.6))
        XCTAssertFalse(h.canRedo)
    }

    /// A change not yet a step is made one by undo, so redo comes back to it; a new step drops redo.
    func testUndoKeepsAnUncommittedChange() {
        var h = EditHistory(edit(0))
        h.commit(edit(0.3))
        XCTAssertTrue(h.canUndo(edit(0.5)))
        XCTAssertEqual(h.undo(from: edit(0.5)), edit(0.3))
        XCTAssertEqual(h.redo(from: edit(0.3)), edit(0.5))
        h.undo(from: edit(0.5))
        h.commit(edit(0.9))
        XCTAssertFalse(h.canRedo, "a new step")
    }

    /// The Auto baseline goes back and forth with the edit.
    func testTheAutoBaselineIsInTheStep() {
        var h = EditHistory(edit(0))
        h.commit(edit(0.4, auto: 0.4), kind: .auto)
        XCTAssertEqual(h.undo(from: edit(0.4, auto: 0.4)), edit(0))
        XCTAssertEqual(h.redo(from: edit(0)), edit(0.4, auto: 0.4))
    }

    /// Undo Auto: only straight after Auto, and it can be redone.
    func testUndoAuto() {
        var h = EditHistory(edit(0))
        h.commit(edit(0.4, auto: 0.4), kind: .auto)
        XCTAssertTrue(h.canUndoAuto(edit(0.4, auto: 0.4)))
        XCTAssertFalse(h.canUndoAuto(edit(0.5, auto: 0.4)), "changed since")
        XCTAssertEqual(h.undo(from: edit(0.4, auto: 0.4)), edit(0))
        XCTAssertFalse(h.canUndoAuto(edit(0)))
        XCTAssertEqual(h.redo(from: edit(0)), edit(0.4, auto: 0.4))
        XCTAssertTrue(h.canUndoAuto(edit(0.4, auto: 0.4)), "redone, still Auto's")
        h.commit(edit(0.5, auto: 0.4))
        XCTAssertFalse(h.canUndoAuto(edit(0.5, auto: 0.4)))
    }

    /// Replacing the edit adds no step.
    func testReplaceIsNoStep() {
        var h = EditHistory(edit(0))
        h.replace(with: edit(0.7))
        XCTAssertFalse(h.canUndo(edit(0.7)))
        h.commit(edit(0.8))
        XCTAssertEqual(h.undo(from: edit(0.8)), edit(0.7))
    }

    /// Undo stops at the floor; the oldest steps drop off past the limit, the floor with them.
    func testFloorAndLimit() {
        var h = EditHistory(edit(0))
        h.commit(edit(1))
        h.setFloor()
        h.commit(edit(2))
        XCTAssertEqual(h.undo(from: edit(2)), edit(1))
        XCTAssertNil(h.undo(from: edit(1)), "the floor")
        XCTAssertFalse(h.canUndo(edit(1)))
        XCTAssertFalse(h.canUndoAuto(edit(1)))
        // Floors nest: the inner one's scope ends, the outer one's back.
        var nested = EditHistory(edit(0))
        nested.commit(edit(1))
        nested.setFloor()
        nested.commit(edit(2))
        let outer = nested.setFloor()
        nested.commit(edit(3))
        XCTAssertEqual(nested.undo(from: edit(3)), edit(2))
        XCTAssertNil(nested.undo(from: edit(2)), "the inner floor")
        nested.restoreFloor(outer)
        XCTAssertEqual(nested.undo(from: edit(2)), edit(1))
        XCTAssertNil(nested.undo(from: edit(1)), "the outer floor")

        let reopened = h.reopened(at: edit(1))
        XCTAssertTrue(reopened.canUndo(edit(1)), "reopened: no floor")
        var r = reopened
        XCTAssertEqual(r.undo(from: edit(1)), edit(0))

        // 10 steps under the floor, then enough to drop the 5 oldest: the floor moves down 5,
        // and the steps over it can all still be undone.
        var long = EditHistory(edit(0))
        for i in 1...10 { long.commit(edit(Double(i))) }
        long.setFloor()
        let last = EditHistory.limit + 5
        for i in 11...last { long.commit(edit(Double(i))) }
        var current = edit(Double(last)), steps = 0
        while let back = long.undo(from: current) { current = back; steps += 1 }
        XCTAssertEqual(steps, last - 10)
        XCTAssertEqual(current, edit(10), "stopped at the floor")
    }

    /// A rollback restores the edit and both stacks, the steps since gone.
    func testCheckpointAndRollBack() {
        var h = EditHistory(edit(0))
        h.commit(edit(1))
        h.undo(from: edit(1))
        let point = h.checkpoint(edit(0.5))
        h.setFloor()
        h.commit(edit(2))
        h.commit(edit(3))
        XCTAssertEqual(h.rollBack(to: point), edit(0.5))
        XCTAssertEqual(h, point)
        XCTAssertEqual(h.undo(from: edit(0.5)), edit(0), "the step the checkpoint made, then the rest")
    }

    /// Every step's edits changed alike; reopening keeps the steps over the edit as it opens.
    func testMapAndReopen() {
        var h = EditHistory(edit(0))
        h.commit(edit(1, auto: 1))
        h.mapStates { var s = $0; s.contrast = 0.2; return s }
        let back = h.undo(from: h.committed)
        XCTAssertEqual(back?.settings.contrast, 0.2)
        XCTAssertEqual(h.committed.settings.contrast, 0.2)

        var again = EditHistory(edit(0))
        again.commit(edit(1))
        again.setFloor()
        let reopened = again.reopened(at: edit(5))
        XCTAssertEqual(reopened.committed, edit(5))
        var r = reopened
        XCTAssertEqual(r.undo(from: edit(5)), edit(0), "no floor, the old steps")
    }
}
