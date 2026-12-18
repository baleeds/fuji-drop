import XCTest
@testable import LightsmithKit

/// docs/EDIT-RULES-PLAN.md R1: what one Reset covers, and so what one dot means.
final class EditScopeTests: XCTestCase {
    private let fresh = EditSettings()
    private let face = FaceKey(x: 0.4, y: 0.3, width: 0.1)
    private let other = FaceKey(x: 0.7, y: 0.3, width: 0.1)

    /// An edit with something in every scope.
    private func busy() -> (EditSettings, sky: UUID, gradient: UUID) {
        var s = EditSettings()
        s.exposure = 0.5
        s.saturation = 0.2
        s.vignette = -0.3
        s.texture = 0.4
        s.straighten = 2
        s.colorStudio.density = 0.3
        var range = ColorRange(name: "Sky", hue: 220)
        range.saturation = 0.4
        s.colorStudio.ranges = [range]
        s.colorStudio.master.saturation = 0.2
        let sky = s.addMaskItem(.sky)
        s[layer: sky].exposure = -0.4
        s[layer: sky].clarity = 0.2
        var a = s[layer: sky]
        a.colorStudio.ranges = [range]
        a.colorGrading.shadows.saturation = 0.2
        s[layer: sky] = a
        let gradient = s.addMaskItem(.linearGradient)
        s[layer: gradient].exposure = 0.3
        s.setValue(.personExposure, 0.4)
        s.setValue(.skinSaturation, -0.2)
        s.faceIris = 0.5
        s.setValue(.personExposure, -0.3, person: face)
        s.setValue(.faceIris, 0.1, person: face)
        s.setValue(.personShadows, 0.2, person: other)
        return (s, sky, gradient)
    }

    private func scopes(sky: UUID) -> [EditScope] {
        // Remove: the busy edit has no removals.
        EditTool.allCases.filter { $0 != .remove }.map { .tool($0) } + ColorPage.allCases.map { .color($0) }
            + [.mask(sky), .maskSliders(sky, [.exposure]), .maskColor(sky, nil), .maskColor(sky, .ranges), .maskColor(sky, .wheels)]
            + [.person(face), .portraitLayer(.person), .portraitLayer(.skin)]
            + [.portraitControls([.faceIris], person: nil), .portraitControls([.personExposure], person: face)]
    }

    /// Each scope is adjusted in the busy edit; its Reset makes it not, and is what a second
    /// Reset leaves as it is.
    func testResetClearsItsScope() {
        let (s, sky, _) = busy()
        for scope in scopes(sky: sky) {
            XCTAssertTrue(s.isAdjusted(scope, fresh: fresh), "\(scope) adjusted")
            let reset = s.resetting(scope, fresh: fresh)
            XCTAssertFalse(reset.isAdjusted(scope, fresh: fresh), "\(scope) reset")
            XCTAssertEqual(reset.resetting(scope, fresh: fresh), reset, "\(scope) reset twice")
        }
        XCTAssertFalse(fresh.isAdjusted(.tool(.light), fresh: fresh), "a new edit")
    }

    /// A tool's Reset leaves the other tools as they were.
    func testAToolsResetIsItsOwn() {
        let (s, sky, _) = busy()
        for tool in EditTool.allCases {
            let reset = s.resetting(.tool(tool), fresh: fresh)
            for other in EditTool.allCases where other != tool && other.part != tool.part && other != .remove {
                XCTAssertEqual(reset.isAdjusted(.tool(other), fresh: fresh), true, "\(tool)'s Reset leaves \(other)")
            }
        }
        // Masks' Reset takes only the listed masks: Portrait stays.
        let masks = s.resetting(.tool(.masks), fresh: fresh)
        XCTAssertTrue(masks.isAdjusted(.tool(.portrait), fresh: fresh))
        XCTAssertFalse(masks.isAdjusted(.mask(sky), fresh: fresh))
        // Portrait's leaves the listed masks.
        XCTAssertTrue(s.resetting(.tool(.portrait), fresh: fresh).isAdjusted(.mask(sky), fresh: fresh))
    }

    /// Color's pages: each Reset touches its page only, and the three together are the tool's.
    func testColorPagesAddUpToTheTool() {
        let (s, _, _) = busy()
        for page in ColorPage.allCases {
            let reset = s.resetting(.color(page), fresh: fresh)
            for other in ColorPage.allCases where other != page {
                XCTAssertTrue(reset.isAdjusted(.color(other), fresh: fresh), "\(page)'s Reset leaves \(other)")
            }
        }
        var all = s
        for page in ColorPage.allCases { all.reset(.color(page), fresh: fresh) }
        XCTAssertFalse(all.isAdjusted(.tool(.color), fresh: fresh))
        XCTAssertEqual(all, s.resetting(.tool(.color), fresh: fresh))
    }

    /// A mask's Reset leaves the other masks; its sections and pages leave the rest of it.
    func testAMasksResetIsItsOwn() {
        let (s, sky, gradient) = busy()
        let reset = s.resetting(.mask(sky), fresh: fresh)
        XCTAssertTrue(reset.isAdjusted(.mask(gradient), fresh: fresh))
        let exposure = s.resetting(.maskSliders(sky, [.exposure]), fresh: fresh)
        XCTAssertEqual(exposure[layer: sky].clarity, 0.2, "the other sliders stay")
        XCTAssertTrue(exposure.isAdjusted(.maskColor(sky, nil), fresh: fresh))
        let ranges = s.resetting(.maskColor(sky, .ranges), fresh: fresh)
        XCTAssertTrue(ranges.isAdjusted(.maskColor(sky, .wheels), fresh: fresh))
        XCTAssertEqual(ranges[layer: sky].exposure, -0.4)
    }

    /// Portrait: a person's Reset is theirs alone; All's takes everyone's; one person's own value
    /// alone lights the tool, the person and their slider.
    func testPortraitScopes() {
        let (s, _, _) = busy()
        let person = s.resetting(.person(face), fresh: fresh)
        XCTAssertTrue(person.isAdjusted(.portraitControls([.personShadows], person: other), fresh: fresh), "the other person stays")
        XCTAssertEqual(person.allValue(.personExposure), 0.4, "All stays")
        XCTAssertFalse(s.resetting(.tool(.portrait), fresh: fresh).isAdjusted(.person(other), fresh: fresh))

        var own = EditSettings()
        own.setValue(.personExposure, 0.5, person: face)
        XCTAssertTrue(own.isAdjusted(.tool(.portrait), fresh: fresh))
        XCTAssertTrue(own.isAdjusted(.person(face), fresh: fresh))
        XCTAssertTrue(own.isAdjusted(.portraitControls([.personExposure], person: face), fresh: fresh))
        XCTAssertFalse(own.isAdjusted(.portraitControls([.personContrast], person: face), fresh: fresh))
        XCTAssertFalse(own.isAdjusted(.portraitLayer(.person), fresh: fresh), "All's layer unmoved")
        XCTAssertFalse(own.isAdjusted(.person(other), fresh: fresh))
    }

    /// The rule is exact: a value a hair off its reset is changed.
    func testExact() {
        var s = EditSettings()
        s.faceIris = 0.0005
        XCTAssertTrue(s.isAdjusted(.portraitControls([.faceIris], person: nil), fresh: fresh))
        XCTAssertTrue(s.isAdjusted(.tool(.portrait), fresh: fresh))
    }

    /// The dots read directly agree with the definition: what Reset would change.
    func testDirectChecksMatchTheRule() {
        let (s, sky, gradient) = busy()
        var partly = s
        partly.reset(.person(face), fresh: fresh)
        partly.setValue(.personContrast, 0.2, person: other)
        partly[layer: sky].exposure = 0
        let extra: [EditScope] = [.person(other), .portraitControls([.personContrast, .faceIris], person: other),
                                  .portraitControls([.faceIris], person: face), .maskSliders(gradient, [.exposure, .contrast]),
                                  .maskSliders(sky, [.exposure]), .maskSliders(UUID(), [.exposure])]
        for edit in [s, partly, EditSettings()] {
            for scope in scopes(sky: sky) + extra {
                XCTAssertEqual(edit.isAdjusted(scope, fresh: fresh), edit.resetting(scope, fresh: fresh) != edit, "\(scope)")
            }
        }
    }

    /// `EditChanges` holds just the scopes that are adjusted.
    func testChangesMatchTheRule() {
        let (s, sky, _) = busy()
        var partly = s.resetting(.tool(.light), fresh: fresh)
        partly.reset(.color(.editor), fresh: fresh)
        let all = scopes(sky: sky)
        let changes = EditChanges(partly, fresh: fresh, scopes: all)
        for scope in all { XCTAssertEqual(changes.contains(scope), partly.isAdjusted(scope, fresh: fresh), "\(scope)") }
        XCTAssertFalse(changes.contains(.tool(.light)))
        XCTAssertFalse(EditChanges().contains(.tool(.light)))
    }
}
