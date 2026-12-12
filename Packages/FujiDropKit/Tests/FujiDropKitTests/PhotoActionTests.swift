@testable import FujiDropKit
import XCTest

/// The Library's one list of actions (`PhotoAction`): what applies when, and how each reads, the
/// same on the Mac and the iPhone.
final class PhotoActionTests: XCTestCase {
    func testTheMenuHoldsEveryActionOnce() {
        let listed = PhotoAction.menu.flatMap { $0 }
        XCTAssertEqual(Set(listed), Set(PhotoAction.allCases))
        XCTAssertEqual(listed.count, PhotoAction.allCases.count)
        XCTAssertEqual(PhotoAction.menu[2], PhotoAction.presets, "the Presets menu is the menu's own section")
    }

    func testNothingToWorkOnGreysAllButDone() {
        var s = PhotoAction.State(count: 0)
        s.canPaste = true
        s.presets = 2
        XCTAssertEqual(PhotoAction.allCases.filter { $0.isEnabled(s) }, [])
        s.editing = true
        XCTAssertEqual(PhotoAction.allCases.filter { $0.isEnabled(s) }, [.edit], "Done stays")
        XCTAssertEqual(PhotoAction.edit.title(s), "Done")
    }

    func testPastingNeedsACopyAndNothingRunning() {
        var s = PhotoAction.State(count: 3)
        XCTAssertFalse(PhotoAction.pasteEdit.isEnabled(s), "nothing copied")
        s.canPaste = true
        XCTAssertTrue(PhotoAction.pasteEdit.isEnabled(s))
        XCTAssertEqual(PhotoAction.pasteEdit.title(s), "Paste Edit to 3")
        s.busy = true
        XCTAssertFalse(PhotoAction.choosePaste.isEnabled(s))
        XCTAssertFalse(PhotoAction.applyAuto.isEnabled(s))
        XCTAssertTrue(PhotoAction.copyEdit.isEnabled(s), "copying doesn't wait for a paste")
    }

    func testPresetsNeedSomeAndAPhoto() {
        var s = PhotoAction.State(count: 1)
        XCTAssertFalse(PhotoAction.applyPreset.isEnabled(s))
        s.presets = 1
        XCTAssertTrue(PhotoAction.applyPreset.isEnabled(s))
        s.readingPreset = true
        XCTAssertFalse(PhotoAction.newPreset.isEnabled(s))
    }

    func testAPhotoStillInPhotosCanOnlyBeEditedOrDeleted() {
        var s = PhotoAction.State(count: 1, one: .init(variantName: "Main", variants: 2, isMain: false, originalMissing: true))
        s.canPaste = true
        s.presets = 1
        s.inLibrary = false
        XCTAssertEqual(PhotoAction.allCases.filter { $0.isEnabled(s) }, [.edit, .deleteKeepers])
    }

    func testOnePhotoActionsNeedOne() {
        let one = PhotoAction.State.One(variantName: "B&W", variants: 2, isMain: false, originalMissing: true)
        let s = PhotoAction.State(count: 1, one: one)
        for a in [PhotoAction.rename, .makeMain, .findOriginal, .deleteVariant] { XCTAssertTrue(a.isEnabled(s), "\(a)") }
        XCTAssertEqual(PhotoAction.deleteVariant.title(s), "Delete Variant “B&W”…")

        let main = PhotoAction.State(count: 1, one: .init(variantName: "Main", variants: 1, isMain: true, originalMissing: false))
        for a in [PhotoAction.makeMain, .findOriginal, .deleteVariant] { XCTAssertFalse(a.isEnabled(main), "\(a)") }
        XCTAssertEqual(PhotoAction.deleteVariant.title(main), "Delete Variant…")

        let several = PhotoAction.State(count: 2, one: one)
        XCTAssertNil(several.one, "one is only for one")
        XCTAssertFalse(PhotoAction.rename.isEnabled(several))
        XCTAssertEqual(PhotoAction.deleteKeepers.title(several), "Delete 2 Keepers…")
    }
}
