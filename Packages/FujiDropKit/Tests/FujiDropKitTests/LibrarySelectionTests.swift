@testable import FujiDropKit
import XCTest

/// The Library's one selection (`LibrarySelection`): the grid takes whole moments, the gallery's
/// strip single keepers, and both share the same selection, current keeper, paging and what an
/// action works on.
final class LibrarySelectionTests: XCTestCase {
    /// Three moments: a, then b1 b2 b3 (a burst), then c.
    let moments = [["a"], ["b1", "b2", "b3"], ["c"]]

    func testAGridClickTakesTheWholeMomentAndAStripClickOneKeeper() {
        var s = LibrarySelection(moments: moments)
        s.click("b1")
        XCTAssertEqual(s.selectedInOrder, ["b1", "b2", "b3"])
        XCTAssertEqual(s.current, "b1")

        s.byMoment = false
        s.click("b2")
        XCTAssertEqual(s.selectedInOrder, ["b2"])
        XCTAssertEqual(s.current, "b2")
        XCTAssertTrue(s.isSelected(moment: ["b1", "b2", "b3"]), "its tile shows selected in the grid")
    }

    func testCommandClickAddsAndTakesAway() {
        var s = LibrarySelection(moments: moments)
        s.click("a")
        s.click("c", .toggle)
        XCTAssertEqual(s.selectedInOrder, ["a", "c"])
        XCTAssertEqual(s.current, "c")
        s.click("a", .toggle)
        XCTAssertEqual(s.selectedInOrder, ["c"])
        XCTAssertEqual(s.current, "c", "taking one away leaves the current one")
    }

    func testShiftClickExtendsFromTheCurrentOne() {
        var s = LibrarySelection(moments: moments)
        s.click("a")
        s.click("c", .range)
        XCTAssertEqual(s.selectedInOrder, ["a", "b1", "b2", "b3", "c"])

        s.byMoment = false
        s.click("b2")
        s.click("c", .range)
        XCTAssertEqual(s.selectedInOrder, ["b2", "b3", "c"], "keeper by keeper in the strip")

        s.byMoment = true
        s.click("c")
        s.click("b3", .range)
        XCTAssertEqual(s.selectedInOrder, ["b1", "b2", "b3", "c"], "whole moments in the grid")
    }

    func testPagingGoesByMomentInTheGridAndByKeeperInTheGallery() {
        var s = LibrarySelection(moments: moments)
        s.page(1)
        XCTAssertEqual(s.current, "a", "nothing current: the first")
        s.page(1)
        XCTAssertEqual(s.current, "b1")
        XCTAssertEqual(s.selectedInOrder, ["b1", "b2", "b3"])
        s.page(1)
        XCTAssertEqual(s.current, "c")
        XCTAssertNil(s.next(1), "the end")

        s.byMoment = false
        s.page(-1)
        XCTAssertEqual(s.current, "b3")
        XCTAssertEqual(s.selectedInOrder, ["b3"])
    }

    func testActionsWorkOnTheSelectionOrWhatTheMenuWasOpenedOn() {
        var s = LibrarySelection(moments: moments)
        XCTAssertEqual(s.actionKeys(), [])
        s.click("a")
        s.click("c", .toggle)
        XCTAssertEqual(s.actionKeys(), ["a", "c"])
        XCTAssertEqual(s.actionKeys(clicked: "c"), ["a", "c"], "opened on a selected one: the whole selection")
        XCTAssertEqual(s.actionKeys(clicked: "b2"), ["b1", "b2", "b3"], "opened on another: what a click would take")
        s.byMoment = false
        XCTAssertEqual(s.actionKeys(clicked: "b2"), ["b2"])

        s.selectNone()
        XCTAssertEqual(s.actionKeys(), ["c"], "nothing selected: the current one")
        s.selectAll()
        XCTAssertEqual(s.actionKeys().count, 5)
    }

    func testFocusKeepsTheSelectionWhenTheKeeperIsInIt() {
        var s = LibrarySelection(moments: moments)
        s.click("b1")
        s.focus("b3")
        XCTAssertEqual(s.selectedInOrder, ["b1", "b2", "b3"])
        XCTAssertEqual(s.current, "b3")
        s.focus("a")
        XCTAssertEqual(s.selectedInOrder, ["a"])
    }

    func testDeletingOrASyncMovesTheCurrentOneToTheNearestLeft() {
        var s = LibrarySelection(moments: moments, byMoment: false)
        s.click("b2")
        s.click("c", .toggle)
        s.remove(["b2"])
        XCTAssertEqual(s.current, "c", "the current one wasn't deleted: it stays")
        s.click("b2")
        s.remove(["b2"])
        XCTAssertEqual(s.current, "b3", "the next one first")
        XCTAssertEqual(s.selectedInOrder, [])

        s.show([["a"], ["b1"], ["c"]])
        XCTAssertEqual(s.current, "c", "b3 gone in a sync: the nearest left, after it first")
        s.selectAll()
        s.show([["a"], ["c"]])
        XCTAssertEqual(s.selectedInOrder, ["a", "c"])
    }
}
