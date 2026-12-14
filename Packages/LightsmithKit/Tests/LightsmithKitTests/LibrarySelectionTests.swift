@testable import LightsmithKit
import XCTest

/// The Library's one selection (`LibrarySelection`): the grid and the gallery share the same
/// selection, current keeper, paging and what an action works on, one keeper at a time.
final class LibrarySelectionTests: XCTestCase {
    let keys = ["a", "b1", "b2", "b3", "c"]

    func testAClickSelectsOneKeeper() {
        var s = LibrarySelection(keys)
        s.click("b1")
        XCTAssertEqual(s.selectedInOrder, ["b1"], "no moments: just the keeper")
        XCTAssertEqual(s.current, "b1")
    }

    func testToggleAddsAndTakesAway() {
        var s = LibrarySelection(keys)
        s.click("a")
        s.click("c", .toggle)
        XCTAssertEqual(s.selectedInOrder, ["a", "c"])
        XCTAssertEqual(s.current, "c")
        s.click("a", .toggle)
        XCTAssertEqual(s.selectedInOrder, ["c"])
        XCTAssertEqual(s.current, "c", "taking one away leaves the current one")
    }

    func testShiftClickExtendsFromTheCurrentOne() {
        var s = LibrarySelection(keys)
        s.click("b2")
        s.click("c", .range)
        XCTAssertEqual(s.selectedInOrder, ["b2", "b3", "c"])
        s.click("a", .range)
        XCTAssertEqual(s.selectedInOrder, ["a", "b1", "b2", "b3", "c"], "from the new current one")
    }

    func testPagingGoesOneKeeperAtATime() {
        var s = LibrarySelection(keys)
        s.page(1)
        XCTAssertEqual(s.current, "a", "nothing current: the first")
        s.page(1)
        XCTAssertEqual(s.current, "b1")
        XCTAssertEqual(s.selectedInOrder, ["b1"])
        s.page(-1)
        XCTAssertEqual(s.current, "a")
        XCTAssertNil(s.next(-1), "the start")
    }

    func testSelectAllTogglesAndAddLeavesTheRest() {
        var s = LibrarySelection(keys)
        s.click("a")
        s.add("c")
        s.add("zz")
        XCTAssertEqual(s.selectedInOrder, ["a", "c"], "a keeper not shown isn't added")
        XCTAssertEqual(s.current, "a")
        s.toggleAll()
        XCTAssertTrue(s.allSelected)
        s.toggleAll()
        XCTAssertEqual(s.selectedInOrder, [])
        XCTAssertFalse(LibrarySelection().allSelected, "nothing shown: not all selected")
    }

    func testActionsWorkOnTheSelectionOrWhatTheMenuWasOpenedOn() {
        var s = LibrarySelection(keys)
        XCTAssertEqual(s.actionKeys(), [])
        s.click("a")
        s.click("c", .toggle)
        XCTAssertEqual(s.actionKeys(), ["a", "c"])
        XCTAssertEqual(s.actionKeys(clicked: "c"), ["a", "c"], "opened on a selected one: the whole selection")
        XCTAssertEqual(s.actionKeys(clicked: "b2"), ["b2"], "opened on another: that one")

        s.selectNone()
        XCTAssertEqual(s.actionKeys(), ["c"], "nothing selected: the current one")
        s.selectAll()
        XCTAssertEqual(s.actionKeys().count, 5)
        s.clear()
        XCTAssertEqual(s.actionKeys(), [], "cleared: nothing selected or current")
        XCTAssertEqual(s.actionKeys(clicked: "a"), ["a"], "a menu still works on what it was opened on")
    }

    func testFocusKeepsTheSelectionWhenTheKeeperIsInIt() {
        var s = LibrarySelection(keys)
        s.click("b1")
        s.click("b3", .toggle)
        s.focus("b1")
        XCTAssertEqual(s.selectedInOrder, ["b1", "b3"])
        XCTAssertEqual(s.current, "b1")
        s.focus("a")
        XCTAssertEqual(s.selectedInOrder, ["a"])
    }

    func testDeletingOrASyncMovesTheCurrentOneToTheNearestLeft() {
        var s = LibrarySelection(keys)
        s.click("b2")
        s.click("c", .toggle)
        s.remove(["b2"])
        XCTAssertEqual(s.current, "c", "the current one wasn't deleted: it stays")
        s.click("b2")
        s.remove(["b2"])
        XCTAssertEqual(s.current, "b3", "the next one first")
        XCTAssertEqual(s.selectedInOrder, [])

        s.show(["a", "b1", "c"])
        XCTAssertEqual(s.current, "c", "b3 gone in a sync: the nearest left, after it first")
        s.selectAll()
        s.show(["a", "c"])
        XCTAssertEqual(s.selectedInOrder, ["a", "c"])
    }
}
