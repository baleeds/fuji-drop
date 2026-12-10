import CoreImage
import XCTest
@testable import FujiDropKit

/// Brushes (docs/MASKS-PLAN.md M5 step 3): strokes painted on pixels at the reference size, soft
/// at the edge, not building up within a stroke but across strokes, erased; saved as a file named
/// by content that the edit refers to (version 20); rendered over the decode the right way up,
/// combined, held; without their pixels, no mask; nothing measured needed.
final class MaskBrushTests: XCTestCase {
    /// A 3:2 decode: the brush's pixels are 1500 × 1000.
    private let decoded = CGSize(width: 6000, height: 4000)
    private let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 600, height: 400))

    /// The canvas's level at pixel (x, y), top-left origin, 0…1.
    private func level(_ canvas: BrushCanvas, _ x: Int, _ y: Int) -> Double {
        Double(canvas.plane.data[y * canvas.width + x]) / 255
    }

    /// The mask's value at normalized (x, y), top-left origin.
    private func value(_ mask: CIImage, _ x: Double, _ y: Double) -> Float {
        let e = mask.extent
        return EditRenderer.rgbaFloats(mask, bounds: CGRect(x: (e.minX + x * e.width).rounded(.down),
                                                           y: (e.maxY - y * e.height).rounded(.down) - 1, width: 1, height: 1),
                                       colorSpace: nil)[0]
    }

    private func canvas() throws -> BrushCanvas {
        let c = try XCTUnwrap(BrushCanvas(brush: MaskBrush(), decodedSize: decoded))
        XCTAssertEqual([c.width, c.height], [1500, 1000], "the reference size")
        return c
    }

    func testStrokeIsFullAlongItsPathAndSoftAtItsEdge() throws {
        let c = try canvas()
        // Radius 0.02 of the long edge: 30 px; half of it feathered.
        c.begin(size: 0.02, feather: 0.5, erase: false)
        c.paint(to: CGPoint(x: 0.2, y: 0.5))
        c.paint(to: CGPoint(x: 0.6, y: 0.5))
        XCTAssertEqual(level(c, 600, 500), 1, "on the path")
        XCTAssertEqual(level(c, 600, 500 + 10), 1, "inside the hard part")
        let edge = level(c, 600, 500 + 20)
        XCTAssertGreaterThan(edge, 0.1)
        XCTAssertLessThan(edge, 0.9, "the feather")
        XCTAssertEqual(level(c, 600, 500 + 31), 0, "past the radius")
        XCTAssertEqual(level(c, 1200, 500), 0, "past the end")
        XCTAssertEqual(level(c, 300, 500), 1, "the start")
    }

    /// The fade is a share of the brush's radius: at full Feather a stroke's edge follows
    /// `MaskBrush.falloff` from its path out to the radius, a large brush as a small one; already
    /// under a quarter strength halfway out, so it looks even once blended in linear light.
    func testFeatherScalesWithSize() throws {
        XCTAssertEqual(MaskBrush.falloff(0.5), 0.218, accuracy: 0.001)
        for size in [0.02, 0.1] {
            let c = try canvas()
            let r = size * 1500
            c.begin(size: size, feather: 1, erase: false)
            c.paint(to: CGPoint(x: 0.2, y: 0.5))
            c.paint(to: CGPoint(x: 0.8, y: 0.5))
            for share in [0.25, 0.5, 0.75] {
                let k = Int(share * r)
                // The pixel's centre is half a pixel past `k`.
                XCTAssertEqual(level(c, 750, 500 + k), MaskBrush.falloff(1 - (Double(k) + 0.5) / r), accuracy: 0.02,
                               "size \(size), \(share) of the way out")
            }
            XCTAssertEqual(level(c, 750, 500 + Int(r) + 1), 0, "past the radius, size \(size)")
        }
    }

    /// Going back over the edge in the same stroke leaves it as it was; a second stroke over it
    /// fills it in; erasing takes it away.
    func testStrokesBuildUpButNotWithinOne() throws {
        let c = try canvas()
        // A third of the way out (10 px from the dab): about half.
        let edge = 750 + 10
        c.begin(size: 0.02, feather: 1, erase: false)
        c.paint(to: CGPoint(x: 0.5, y: 0.5))
        let once = level(c, edge, 500)
        XCTAssertGreaterThan(once, 0.2)
        XCTAssertLessThan(once, 0.8)
        // Back and forth over the same spot, the same stroke.
        for _ in 0..<5 {
            c.paint(to: CGPoint(x: 0.5, y: 0.52))
            c.paint(to: CGPoint(x: 0.5, y: 0.5))
        }
        XCTAssertEqual(level(c, edge, 500), once, accuracy: 0.01, "one stroke covers once")
        c.begin(size: 0.02, feather: 1, erase: false)
        c.paint(to: CGPoint(x: 0.5, y: 0.5))
        let twice = level(c, edge, 500)
        XCTAssertEqual(twice, once + (1 - once) * once, accuracy: 0.01, "a second stroke adds as a screen does")
        c.begin(size: 0.05, feather: 0, erase: true)
        c.paint(to: CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(level(c, 750, 500), 0, "erased")
        XCTAssertEqual(level(c, edge, 500), 0)
    }

    /// Finished, its pixels are a file named by their content, which reads back the same on
    /// another device (a fresh `DrawnMasks` given the PNG), and paints on from there.
    func testFinishedStrokeIsAFile() throws {
        let c = try canvas()
        c.begin(size: 0.03, feather: 0.3, erase: false)
        c.paint(to: CGPoint(x: 0.1, y: 0.1))
        c.paint(to: CGPoint(x: 0.3, y: 0.2))
        let mine = DrawnMasks()
        let (brush, png) = try XCTUnwrap(c.finish(drawn: mine))
        let file = try XCTUnwrap(brush.file)
        let data = try XCTUnwrap(png)
        XCTAssertFalse(DrawnMasks.isLive(file))
        XCTAssertEqual(file.fileName, "\(file.hash).png")
        XCTAssertLessThan(file.boxWidth, 1500, "cropped to what's painted")
        XCTAssertTrue(mine.has(file))
        let theirs = DrawnMasks()
        XCTAssertFalse(theirs.has(file))
        XCTAssertNil(BrushCanvas(brush: brush, decodedSize: decoded, drawn: theirs), "can't paint on pixels not here")
        theirs.add(file, png: data)
        XCTAssertEqual(theirs.plane(file), c.plane)
        let again = try XCTUnwrap(BrushCanvas(brush: brush, decodedSize: decoded, drawn: theirs))
        XCTAssertEqual(again.plane, c.plane)
        // The same pixels, the same name.
        XCTAssertEqual(again.finish(drawn: theirs)?.brush, brush)
        // Nothing painted: no file to save, and nothing selected.
        let empty = try XCTUnwrap(try canvas().finish(drawn: mine))
        XCTAssertNil(empty.png)
        XCTAssertTrue(try XCTUnwrap(empty.brush.file).isEmpty)
    }

    func testStrokesUndoAndRedo() throws {
        let strokes = BrushStrokes(), layer = UUID(), part = UUID(), size = CGSize(width: 3000, height: 2000)
        func stroke(_ brush: MaskBrush, at x: Double) throws -> MaskBrush {
            XCTAssertTrue(strokes.begin(brush, key: "k", layer: layer, selection: part, decodedSize: size,
                                        size: 0.03, feather: 0.5, erase: false))
            _ = strokes.paint(to: CGPoint(x: x, y: 0.5))
            return try XCTUnwrap(strokes.end()?.kept?.brush)
        }
        let empty = MaskBrush()
        XCTAssertFalse(strokes.canUndo(empty, layer: layer, selection: part))
        let one = try stroke(empty, at: 0.2)
        let two = try stroke(one, at: 0.7)
        XCTAssertNotEqual(one, two)
        XCTAssertEqual(strokes.undo(two, layer: layer, selection: part), one)
        XCTAssertEqual(strokes.undo(one, layer: layer, selection: part), empty)
        XCTAssertNil(strokes.undo(empty, layer: layer, selection: part), "nothing left")
        XCTAssertEqual(strokes.redo(empty, layer: layer, selection: part), one)
        XCTAssertFalse(strokes.canRedo(two, layer: layer, selection: part), "the brush isn't as the undo left it")
        XCTAssertFalse(strokes.canUndo(one, layer: layer, selection: UUID()), "another part's")
        // Painting again from the undone state: the stroke after it's gone, and it paints on its pixels.
        let three = try stroke(one, at: 0.4)
        XCTAssertFalse(strokes.canRedo(three, layer: layer, selection: part))
        XCTAssertEqual(strokes.undo(three, layer: layer, selection: part), one)
        strokes.forget()
        XCTAssertFalse(strokes.canRedo(one, layer: layer, selection: part))
    }

    func testKeepsPNGsUpToABudget() throws {
        func painted(at x: Double) throws -> (MaskFile, Data) {
            let c = try canvas()
            c.begin(size: 0.03, feather: 0.3, erase: false)
            c.paint(to: CGPoint(x: x, y: 0.2))
            let (brush, png) = try XCTUnwrap(c.finish(drawn: DrawnMasks()))
            return (try XCTUnwrap(brush.file), try XCTUnwrap(png))
        }
        let (a, pa) = try painted(at: 0.1), (b, pb) = try painted(at: 0.5), (c, pc) = try painted(at: 0.8)
        let drawn = DrawnMasks(pngBytesKept: pa.count + pb.count)
        drawn.add(a, png: pa)
        drawn.add(b, png: pb)
        XCTAssertNotNil(drawn.plane(a), "a used: b's now the oldest")
        drawn.add(c, png: pc)
        XCTAssertTrue(drawn.has(a))
        XCTAssertFalse(drawn.has(b), "let go: read again from the library when needed")
        XCTAssertTrue(drawn.has(c))

        // A file whose picture's in use keeps its PNG; one whose PNG went still gives its pixels
        // from its picture (it counts as here).
        let used = DrawnMasks(pngBytesKept: pa.count + pb.count)
        used.add(a, png: pa)
        XCTAssertNotNil(used.image(a))
        used.add(b, png: pb)
        XCTAssertNotNil(used.image(a), "the picture's use keeps a's PNG too")
        used.add(c, png: pc)
        XCTAssertTrue(used.has(a))
        let reference = try XCTUnwrap(a.plane(pa))
        XCTAssertEqual(used.plane(a)?.data, reference.data)
        // And with the PNG gone, from the picture.
        let lost = DrawnMasks(pngBytesKept: 1)
        lost.add(a, png: pa)
        XCTAssertNotNil(lost.image(a))
        lost.add(b, png: pb)
        XCTAssertTrue(lost.has(a), "its picture's kept")
        XCTAssertEqual(lost.plane(a)?.data, reference.data, "from the picture")
    }

    func testStrokesOneAtATimeOnAPart() throws {
        let strokes = BrushStrokes(), layer = UUID(), part = UUID(), size = CGSize(width: 3000, height: 2000)
        XCTAssertTrue(strokes.begin(MaskBrush(), key: "k", layer: layer, selection: part, decodedSize: size,
                                    size: 0.05, feather: 0.5, erase: false))
        XCTAssertFalse(strokes.begin(MaskBrush(), key: "k", layer: layer, selection: part, decodedSize: size,
                                     size: 0.05, feather: 0.5, erase: false), "one at a time")
        let painted = try XCTUnwrap(strokes.paint(to: CGPoint(x: 0.5, y: 0.5)))
        XCTAssertEqual(painted.layer, layer)
        let ended = try XCTUnwrap(strokes.end())
        XCTAssertEqual(ended.key, "k")
        let kept = try XCTUnwrap(ended.kept)
        XCTAssertNotNil(kept.brush.file)
        XCTAssertNotNil(kept.png)
        XCTAssertNil(strokes.end(), "none under way")

        // Taken back: nothing painted to end.
        XCTAssertTrue(strokes.begin(kept.brush, key: "k", layer: layer, selection: part, decodedSize: size,
                                    size: 0.05, feather: 0.5, erase: true))
        strokes.cancel()
        XCTAssertFalse(strokes.isPainting)
        XCTAssertNil(strokes.paint(to: CGPoint(x: 0.4, y: 0.4)))
    }

    func testBrushMaskSavesAndLoads() throws {
        var s = EditSettings()
        let id = s.addMaskItem(.brush)
        s[layer: id].exposure = 0.5
        let i = try XCTUnwrap(s.layerIndex(id: id))
        XCTAssertEqual(s.layers[i].region, .brush)
        XCTAssertEqual(s.layers[i].title, "Brush")
        XCTAssertEqual(s.forStorage.version, EditSettings.maskSelectionsVersion)
        XCTAssertEqual(s.drawnFiles, [], "nothing painted yet")
        let c = try canvas()
        c.begin(size: 0.02, feather: 0.5, erase: false)
        c.paint(to: CGPoint(x: 0.5, y: 0.5))
        let painted = try XCTUnwrap(c.finish(drawn: DrawnMasks()))
        // Painting: a stand-in, until the stroke is a file.
        s[brush: id, selection: id] = c.painting(drawn: DrawnMasks())
        XCTAssertTrue(DrawnMasks.isLive(try XCTUnwrap(s[brush: id, selection: id]?.file)))
        s[brush: id, selection: id] = painted.brush
        // A brush added to a sky mask too.
        let sky = s.addLayer(.sky)
        let added = try XCTUnwrap(s.addSelection(.brush, mode: .subtract, toLayer: s.layers[sky].id))
        s[brush: s.layers[sky].id, selection: added] = painted.brush
        XCTAssertEqual(s.drawnFiles, [painted.brush.file, painted.brush.file])
        // The sky mask has no adjustments: its brush is loaded (Show Mask) but not needed to render.
        XCTAssertEqual(s.activeDrawnFiles, [painted.brush.file])
        let saved = try s.encoded()
        XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains(#""brush":{"file""#))
        let loaded = try XCTUnwrap(EditSettings.decode(saved))
        XCTAssertEqual(loaded, s)
        XCTAssertFalse(loaded.hasUnreadableLayers)
        // A brush isn't set on a gradient through the subscript.
        let gradient = s.addMaskItem(.linearGradient)
        s[brush: gradient, selection: gradient] = painted.brush
        XCTAssertNil(s[brush: gradient, selection: gradient])
    }

    /// Painted at the top left, it renders at the top left of the decode (Core Image's y is up),
    /// whatever the decode's size; combined with a gradient; held on its pixels.
    func testRendersTheRightWayUpAndHeld() throws {
        let c = try canvas()
        c.begin(size: 0.05, feather: 0, erase: false)
        c.paint(to: CGPoint(x: 0.15, y: 0.15))
        let (brush, _) = try XCTUnwrap(c.finish())
        let held = HeldMaps(rect: guide.extent)
        var l = Mask(MaskSelection(source: .brush(brush)))
        func resolve() throws -> CIImage {
            try XCTUnwrap(EditRenderer.$heldMaps.withValue(held) {
                EditRenderer.MaskResolver(masks: .unmeasured, guide: guide).mask(l)
            })
        }
        let mask = try resolve()
        XCTAssertEqual(mask.extent, guide.extent)
        XCTAssertEqual(value(mask, 0.15, 0.15), 1, accuracy: 0.02, "top left")
        XCTAssertEqual(value(mask, 0.15, 0.85), 0, accuracy: 0.02, "not bottom left")
        XCTAssertEqual(value(mask, 0.85, 0.15), 0, accuracy: 0.02)
        _ = try resolve()
        XCTAssertEqual(held.made, 1, "held on its pixels")
        // Less a linear gradient over the top tenth.
        l.addSelection(MaskSelection(source: .gradient(.linear(GradientLine(start: CGPoint(x: 0.5, y: 0.1), end: CGPoint(x: 0.5, y: 0.11))))),
                       mode: .subtract)
        let less = try resolve()
        XCTAssertEqual(value(less, 0.15, 0.05), 0, accuracy: 0.02, "taken out")
        XCTAssertEqual(value(less, 0.15, 0.15), 1, accuracy: 0.02)
        // A stroke being painted: rendered, not held (a new one comes with every move).
        let painting = c.painting()
        let madeBefore = held.made
        let live = try XCTUnwrap(EditRenderer.$heldMaps.withValue(held) {
            EditRenderer.MaskResolver(masks: .unmeasured, guide: guide).mask(Mask(MaskSelection(source: .brush(painting))))
        })
        XCTAssertEqual(value(live, 0.15, 0.15), 1, accuracy: 0.02)
        XCTAssertEqual(held.made, madeBefore)
        // Inverted.
        l.removeSelection(id: l.selections[1].id)
        l.inverted = true
        XCTAssertEqual(value(try resolve(), 0.85, 0.85), 1, accuracy: 0.02)
    }

    /// Without its pixels (not fetched yet) a brush is no mask as a mask's own selection, and
    /// empty as a later one; one with nothing painted is empty.
    func testMissingPixels() throws {
        let c = try canvas()
        c.begin(size: 0.05, feather: 0, erase: false)
        c.paint(to: CGPoint(x: 0.5, y: 0.5))
        let (brush, _) = try XCTUnwrap(c.finish(drawn: DrawnMasks()))   // not in `shared`
        let resolver = EditRenderer.MaskResolver(masks: .unmeasured, guide: guide)
        XCTAssertFalse(DrawnMasks.shared.has(try XCTUnwrap(brush.file)))
        var l = Mask(MaskSelection(source: .brush(brush)))
        XCTAssertNil(resolver.mask(l))
        l = Mask(.brush)
        XCTAssertEqual(value(try XCTUnwrap(resolver.mask(l)), 0.5, 0.5), 0, "nothing painted")
        l.addSelection(MaskSelection(source: .brush(brush)), mode: .add)
        l.inverted = true
        XCTAssertEqual(value(try XCTUnwrap(resolver.mask(l)), 0.5, 0.5), 1, "empty, then added")
    }

    /// A stroke being painted: a render that asks for an earlier state after it's gone gets the
    /// latest, never nothing; a mask combining it isn't held (new every move); a mask combining a
    /// brush with nothing painted is (the same empty image each render).
    func testPaintingRendersAndHolds() throws {
        let c = try canvas()
        c.begin(size: 0.05, feather: 0, erase: false)
        c.paint(to: CGPoint(x: 0.2, y: 0.5))
        let first = c.painting()
        for x in stride(from: 0.25, through: 0.6, by: 0.05) {
            c.paint(to: CGPoint(x: x, y: 0.5))
            _ = c.painting()
        }
        let firstFile = try XCTUnwrap(first.file)
        XCTAssertTrue(DrawnMasks.shared.has(firstFile))
        let resolver = EditRenderer.MaskResolver(masks: .unmeasured, guide: guide)
        let late = try XCTUnwrap(resolver.mask(Mask(MaskSelection(source: .brush(first)))))
        XCTAssertEqual(value(late, 0.55, 0.5), 1, accuracy: 0.02, "the latest stroke")

        let held = HeldMaps(rect: guide.extent)
        func made(_ l: Mask) throws -> Int {
            let before = held.made
            _ = try XCTUnwrap(EditRenderer.$heldMaps.withValue(held) { EditRenderer.MaskResolver(masks: .unmeasured, guide: guide).mask(l) })
            return held.made - before
        }
        var live = Mask(.brush)
        live.addSelection(MaskSelection(source: .brush(c.painting())), mode: .add)
        XCTAssertEqual(try made(live), 0, "painting: not held")
        var empty = Mask(.brush)
        empty.addSelection(MaskSelection(source: .brush(try XCTUnwrap(c.finish()).brush)), mode: .add)
        _ = try made(empty)
        XCTAssertEqual(try made(empty), 0, "held from the render before")
    }

    /// A mask of brushes needs nothing measured, and renders without the photo's masks.
    func testNeedsNothingMeasured() throws {
        let c = try canvas()
        c.begin(size: 0.1, feather: 0, erase: false)
        c.paint(to: CGPoint(x: 0.2, y: 0.5))
        let (brush, _) = try XCTUnwrap(c.finish())
        var s = EditSettings()
        let id = s.addMaskItem(.brush)
        s[brush: id, selection: id] = brush
        s[layer: id].exposure = -1
        XCTAssertTrue(s.usesMasks)
        XCTAssertFalse(s.needsMasks)
        let light = CIImage(color: CIColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
            .cropped(to: guide.extent)
        let plain = EditRenderer.finish(light, settings: EditSettings(), analysis: nil, masks: nil)
        let painted = EditRenderer.finish(light, settings: s, analysis: nil, masks: nil)
        XCTAssertLessThan(value(painted, 0.2, 0.5), value(plain, 0.2, 0.5) * 0.7, "darker where painted")
        XCTAssertEqual(value(painted, 0.8, 0.5), value(plain, 0.8, 0.5), accuracy: 0.0005, "as it was elsewhere")
    }
}
