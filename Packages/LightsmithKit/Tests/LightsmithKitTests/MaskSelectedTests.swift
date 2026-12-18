import CoreImage
import CoreImage.CIFilterBuiltins
import XCTest
@testable import LightsmithKit

/// Smart selections (docs/MASKS-PLAN.md M5 step 4): saved with their taps, box and files (version
/// 19); a tap more starts the pixels over; rendered from the matte once there, else the
/// selection, the right way up, with Choke and Feather, held; without their pixels, no mask;
/// nothing measured needed. Vision's selection itself on a made-up picture, where it's on this Mac.
final class MaskSelectedTests: XCTestCase {
    private let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 600, height: 400))

    /// The mask's value at normalized (x, y), top-left origin.
    private func value(_ mask: CIImage, _ x: Double, _ y: Double) -> Float {
        let e = mask.extent
        return EditRenderer.rgbaFloats(mask, bounds: CGRect(x: (e.minX + x * e.width).rounded(.down),
                                                           y: (e.maxY - y * e.height).rounded(.down) - 1, width: 1, height: 1),
                                       colorSpace: nil)[0]
    }

    /// A plane `width` × `height` full over the rect (normalized, top-left origin), kept in `drawn`.
    private func file(_ rect: CGRect, width: Int = 1500, height: Int = 1000, drawn: DrawnMasks = .shared) throws -> MaskFile {
        var data = Data(count: width * height)
        let x0 = Int(rect.minX * Double(width)), x1 = Int(rect.maxX * Double(width))
        let y0 = Int(rect.minY * Double(height)), y1 = Int(rect.maxY * Double(height))
        for y in y0..<y1 { for x in x0..<x1 { data[y * width + x] = 255 } }
        let plane = MaskPlane(x: 0, y: 0, width: width, height: height, depth: .uint8, data: data)
        return try XCTUnwrap(drawn.keep(plane)).file
    }

    func testSavesAndLoads() throws {
        var s = EditSettings()
        let id = s.addMaskItem(.selected)
        s[layer: id].exposure = 0.5
        let i = try XCTUnwrap(s.layerIndex(id: id))
        XCTAssertEqual(s.layers[i].region, .selected)
        XCTAssertEqual(s.layers[i].title, "Object")
        XCTAssertTrue(s.layers[i].isDrawn)
        XCTAssertEqual(s.forStorage.version, EditSettings.drawnStopsVersion, "its Exposure blended in stops")
        XCTAssertEqual(s.drawnFiles, [], "nothing selected yet")
        let selection = try file(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let matte = try file(CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.2), width: 3000, height: 2000)
        var selected = MaskSelected().adding(.init(CGPoint(x: 0.2, y: 0.2))).adding(.init(CGPoint(x: 0.5, y: 0.5), included: false))
        selected.file = selection
        XCTAssertTrue(selected.needsMatting)
        s[selected: id, selection: id] = selected
        XCTAssertEqual(s.drawnFiles, [selection])
        selected.matted = matte
        XCTAssertFalse(selected.needsMatting)
        s[selected: id, selection: id] = selected
        XCTAssertEqual(s.drawnFiles, [matte], "the matte, once done: what renders")
        // One subtracted from a sky mask, from a box.
        let sky = s.addLayer(.sky)
        let added = try XCTUnwrap(s.addSelection(.selected, mode: .subtract, toLayer: s.layers[sky].id))
        var boxed = MaskSelected.boxed(CGRect(x: 0.6, y: 0.1, width: -0.2, height: 0.3))
        XCTAssertEqual(boxed.parts.first?.box?.rect.minX ?? 0, 0.4, accuracy: 1e-9, "standardized")
        boxed.file = selection
        s[selected: s.layers[sky].id, selection: added] = boxed
        let saved = try s.encoded()
        XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains(#""selected":{"#))
        let loaded = try XCTUnwrap(EditSettings.decode(saved))
        XCTAssertEqual(loaded, s)
        XCTAssertEqual(loaded[selected: id, selection: id]?.parts.flatMap(\.taps).map(\.included), [true, false])
        XCTAssertFalse(loaded.hasUnreadableLayers)
        // Not set on a brush through the subscript.
        let brush = s.addMaskItem(.brush)
        s[selected: brush, selection: brush] = selected
        XCTAssertNil(s[selected: brush, selection: brush])
    }

    /// A tap more starts the pixels over (selected again, matted again); the first tap is always
    /// included (it starts the selection).
    func testGoingBackKeepsMattesThatLanded() throws {
        var before = EditSettings()
        let id = before.addMaskItem(.selected)
        let selection = try file(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let matte = try file(CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.2), width: 3000, height: 2000)
        var object = MaskSelected().adding(.init(CGPoint(x: 0.2, y: 0.2)))
        object.file = selection
        before[selected: id, selection: id] = object
        var later = before
        object.matted = matte
        later[selected: id, selection: id] = object
        let other = later.addMaskItem(.brush)
        let kept = before.keepingMattes(of: later)
        XCTAssertEqual(kept[selected: id, selection: id]?.matted, matte, "the matte that landed")
        XCTAssertNil(kept.layerIndex(id: other), "nothing else of later")
        // Selected again later: not that one's matte.
        var reselected = later
        reselected[selected: id, selection: id] = MaskSelected(parts: object.parts, file: matte, matted: matte)
        XCTAssertNil(before.keepingMattes(of: reselected)[selected: id, selection: id]?.matted)
    }

    func testTapsStartThePixelsOver() throws {
        var s = MaskSelected().adding(.init(CGPoint(x: 0.3, y: 0.3), included: false))
        XCTAssertEqual(s.parts.flatMap(\.taps).map(\.included), [true])
        s.file = try file(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        s.matted = s.file
        let more = s.adding(.init(CGPoint(x: 0.4, y: 0.4), included: false))
        XCTAssertEqual(more.parts.flatMap(\.taps).map(\.included), [true, false])
        XCTAssertNil(more.file)
        XCTAssertNil(more.matted)
        XCTAssertFalse(more.needsMatting, "nothing to matte yet")
        let boxed = MaskSelected.boxed(CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)).adding(.init(CGPoint(x: 0.2, y: 0.2), included: false))
        XCTAssertEqual(boxed.parts.flatMap(\.taps).map(\.included), [false], "after a box, a tap can leave out")
    }

    /// A stroke painted to include is another object; one to leave out, points along it left out
    /// of every object (nothing, before there's one); an included click refines the last object.
    func testStrokesAddObjectsOrLeaveOut() throws {
        let line = MaskSelected.Stroke([CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.5, y: 0.1), CGPoint(x: 0.5, y: 0.5)], width: 0.02)
        XCTAssertEqual(line.path.count, 3)
        let spread = line.spread(5)
        XCTAssertEqual(spread.count, 5)
        XCTAssertEqual(spread[2].x, 0.5, accuracy: 1e-9, "halfway along: the corner")
        XCTAssertEqual(spread[4], CGPoint(x: 0.5, y: 0.5))
        XCTAssertTrue(MaskSelected().adding(line, included: false).isEmpty, "nothing to leave out of")
        let painted = MaskSelected().adding(line, included: true)
        XCTAssertEqual(painted.parts, [MaskSelected.Part(stroke: line)])
        let two = painted.adding(.init(CGPoint(x: 0.8, y: 0.8))).adding(line, included: true)
        XCTAssertEqual(two.parts.count, 2)
        XCTAssertEqual(two.parts[0].taps.map(\.point), [CGPoint(x: 0.8, y: 0.8)], "a click refines the last object")
        var left = two.adding(line, included: false)
        XCTAssertEqual(left.parts.map { $0.taps.filter { !$0.included }.count }, [MaskSelected.pointsLeftOut, MaskSelected.pointsLeftOut])
        left.file = try file(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        XCTAssertNil(left.adding(.init(CGPoint(x: 0.3, y: 0.3), included: false)).file, "the pixels start over")
        // Saved and loaded; one saved before it had parts loads as one.
        let data = try JSONEncoder().encode(left)
        XCTAssertEqual(try JSONDecoder().decode(MaskSelected.self, from: data), left)
        let old = #"{"box":{"x":0.1,"y":0.2,"width":0.3,"height":0.4},"taps":[{"x":0.2,"y":0.3,"included":false}]}"#
        let loaded = try JSONDecoder().decode(MaskSelected.self, from: Data(old.utf8))
        XCTAssertEqual(loaded.parts, [MaskSelected.Part(box: .init(CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)),
                                                         taps: [.init(CGPoint(x: 0.2, y: 0.3), included: false)])])
        XCTAssertTrue(try JSONDecoder().decode(MaskSelected.self, from: Data("{}".utf8)).isEmpty)
    }

    /// The matte renders once there, else the selection; at the top left of the decode (Core
    /// Image's y is up); Choke grows it; held on its pixels and steps.
    func testRendersTheMatteTheRightWayUpWithSteps() throws {
        var selected = MaskSelected(parts: [.init(taps: [.init(CGPoint(x: 0.2, y: 0.2))])])
        selected.file = try file(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let held = HeldMaps(rect: guide.extent)
        var l = Mask(MaskSelection(source: .selected(selected)))
        func resolve() throws -> CIImage {
            try XCTUnwrap(EditRenderer.$heldMaps.withValue(held) {
                EditRenderer.MaskResolver(masks: .unmeasured, guide: guide).mask(l)
            })
        }
        var mask = try resolve()
        XCTAssertEqual(mask.extent, guide.extent)
        XCTAssertEqual(value(mask, 0.2, 0.2), 1, accuracy: 0.02, "top left")
        XCTAssertEqual(value(mask, 0.2, 0.8), 0, accuracy: 0.02, "not bottom left")
        XCTAssertEqual(value(mask, 0.33, 0.2), 0, accuracy: 0.02)
        _ = try resolve()
        XCTAssertEqual(held.made, 1, "held on its pixels")
        // The matte, at the matting size, a little wider.
        selected.matted = try file(CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.2), width: 3000, height: 2000)
        l.selections[0].source = .selected(selected)
        mask = try resolve()
        XCTAssertEqual(value(mask, 0.33, 0.2), 1, accuracy: 0.02, "the matte")
        // Choked out: wider again, made once more.
        l.steps = MaskSteps(choke: 1)
        let made = held.made
        mask = try resolve()
        XCTAssertEqual(value(mask, 0.36, 0.2), 1, accuracy: 0.02, "grown")
        _ = try resolve()
        XCTAssertEqual(held.made, made + 1)
        // Inverted.
        l.inverted = true
        XCTAssertEqual(value(try resolve(), 0.8, 0.8), 1, accuracy: 0.02)
    }

    /// Without its pixels (not fetched yet) it's no mask as a mask's own selection, and empty as a
    /// later one; one with nothing selected is empty. A mask of them needs nothing measured.
    func testMissingPixelsAndNothingMeasured() throws {
        let away = try file(CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), drawn: DrawnMasks())   // not in `shared`
        let resolver = EditRenderer.MaskResolver(masks: .unmeasured, guide: guide)
        var l = Mask(MaskSelection(source: .selected(MaskSelected(parts: [.init(taps: [.init(CGPoint(x: 0.5, y: 0.5))])], file: away))))
        XCTAssertNil(resolver.mask(l))
        l = Mask(.selected)
        XCTAssertEqual(value(try XCTUnwrap(resolver.mask(l)), 0.5, 0.5), 0, "nothing selected")
        l.addSelection(MaskSelection(source: .selected(MaskSelected(file: away))), mode: .add)
        l.inverted = true
        XCTAssertEqual(value(try XCTUnwrap(resolver.mask(l)), 0.5, 0.5), 1, "empty, then added")

        var s = EditSettings()
        let id = s.addMaskItem(.selected)
        s[selected: id, selection: id] = MaskSelected(parts: [.init(taps: [.init(CGPoint(x: 0.5, y: 0.5))])], file: try file(CGRect(x: 0, y: 0, width: 0.5, height: 1)))
        s[layer: id].exposure = -1
        XCTAssertTrue(s.usesMasks)
        XCTAssertFalse(s.needsMasks)
    }

    #if compiler(>=6.4)
    /// Vision's selection of a tap on a made-up picture (a red disk at the top left on grey): the
    /// disk, the right way up; a box around it the same; the selection asked again with a tap more
    /// reuses the request. Gets the model if it isn't on this Mac.
    func testSelectsWhatsTapped() async throws {
        guard #available(macOS 27, iOS 27, *) else { throw XCTSkip("Needs macOS 27.") }
        do { try await SmartSelector.prepare() } catch { throw XCTSkip("Vision's segmentation model isn't to be had: \(error)") }
        let (w, h) = (900.0, 600.0)
        let g = CIFilter.radialGradient()
        (g.center, g.radius0, g.radius1) = (CGPoint(x: 0.25 * w, y: h - 0.3 * h), 110, 112)
        (g.color0, g.color1) = (CIColor(red: 0.9, green: 0.1, blue: 0.1), CIColor(red: 0.45, green: 0.45, blue: 0.45))
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(g.outputImage!.cropped(to: extent), from: extent,
                                                                  format: .RGBA8, colorSpace: SRGB.space))
        let selector = SmartSelector(picture: cg)
        func level(_ plane: MaskPlane, _ x: Double, _ y: Double) -> Double {
            Double(plane.data[Int(y * Double(plane.height)) * plane.width + Int(x * Double(plane.width))]) / 255
        }
        let tapped = MaskSelected().adding(.init(CGPoint(x: 0.25, y: 0.3)))
        let plane = try await XCTUnwrapAsync(try await selector.select(tapped))
        XCTAssertEqual([plane.width, plane.height], [900, 600], "the picture's size")
        XCTAssertGreaterThan(level(plane, 0.25, 0.3), 0.5, "the disk")
        XCTAssertLessThan(level(plane, 0.75, 0.7), 0.1, "not the grey across from it")
        XCTAssertLessThan(level(plane, 0.25, 0.75), 0.1, "not below it")
        let more = try await XCTUnwrapAsync(try await selector.select(tapped.adding(.init(CGPoint(x: 0.27, y: 0.32)))))
        XCTAssertGreaterThan(level(more, 0.25, 0.3), 0.5)
        let boxed = try await XCTUnwrapAsync(try await selector.select(.boxed(CGRect(x: 0.1, y: 0.05, width: 0.3, height: 0.5))))
        XCTAssertGreaterThan(level(boxed, 0.25, 0.3), 0.5, "the disk in the box")
        XCTAssertLessThan(level(boxed, 0.75, 0.7), 0.1)
        // Painted over, circled, and with a second object painted over (a disk at the bottom right).
        let over = MaskSelected.Stroke([CGPoint(x: 0.2, y: 0.3), CGPoint(x: 0.3, y: 0.3)], width: 0.02)
        let painted = try await XCTUnwrapAsync(try await selector.select(MaskSelected().adding(over, included: true)))
        XCTAssertGreaterThan(level(painted, 0.25, 0.3), 0.5, "the disk painted over")
        XCTAssertLessThan(level(painted, 0.75, 0.7), 0.1)
        let ring = MaskSelected.Stroke((0...24).map { i in
            let a = Double(i) / 24 * 2 * .pi
            return CGPoint(x: 0.25 + 0.17 * cos(a), y: 0.3 + 0.25 * sin(a))
        }, width: 0.01)
        let circled = try await XCTUnwrapAsync(try await selector.select(MaskSelected().adding(ring, included: true)))
        XCTAssertGreaterThan(level(circled, 0.25, 0.3), 0.5, "the disk circled")
        XCTAssertLessThan(level(circled, 0.75, 0.7), 0.1)
    }

    /// On a photo (DSCF0003, or LIGHTSMITH_ONLY's first, under LIGHTSMITH_RAF_DIR): each tap
    /// (LIGHTSMITH_TAPS "x,y;x,y", normalized, top-left; else the middle) selected, then matted at
    /// the matting size over the photo: mostly where the selection was, at the size the Subject is
    /// matted. Writes each selection and matte tinted over the picture to build/smart-select/ to
    /// look at.
    func testMattesOnAPhoto() async throws {
        guard #available(macOS 27, iOS 27, *) else { throw XCTSkip("Needs macOS 27.") }
        let env = ProcessInfo.processInfo.environment
        let name = env["LIGHTSMITH_ONLY"]?.split(separator: ",").first.map(String.init) ?? "DSCF0003"
        let rafs = try AutoReference.rafsUnderFolder()
        let url = try XCTUnwrap(rafs.first { $0.deletingPathExtension().lastPathComponent == name }, "\(name) under LIGHTSMITH_RAF_DIR")
        do { try await SmartSelector.prepare() } catch { throw XCTSkip("Vision's segmentation model isn't to be had: \(error)") }
        let source = try EditRenderer.Source(url: url)
        let picture = try PhotoReading(reference: source).picture
        let taps: [CGPoint] = (env["LIGHTSMITH_TAPS"] ?? "0.5,0.5").split(separator: ";").compactMap {
            let v = $0.split(separator: ",").compactMap { Double($0) }
            return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
        }
        let selector = SmartSelector(picture: picture)
        let scale = ReferenceDecode.mattingScale(for: source)
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/smart-select")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pic = CIImage(cgImage: picture)
        for tap in taps {
            let plane = try await XCTUnwrapAsync(try await selector.select(MaskSelected().adding(.init(tap))))
            let drawn = DrawnMasks()
            let file = try XCTUnwrap(drawn.keep(plane)).file
            let clock = ContinuousClock(), start = clock.now
            let matte = try XCTUnwrap(try MaskSelected.matted(file, source: source, drawn: drawn))
            XCTAssertEqual(Double(max(matte.width, matte.height)), Double(max(source.size.width, source.size.height)) * scale, accuracy: 2,
                           "the matting size")
            // Mostly where the selection was.
            let a = plane.share, b = matte.share
            print(String(format: "%@ at (%.3f, %.3f): selected %.2f%%, matted %.2f%% in %@", name, tap.x, tap.y, 100 * a, 100 * b,
                         "\(clock.now - start)"))
            XCTAssertGreaterThan(a, 0.001, "something selected")
            XCTAssertEqual(b, a, accuracy: a * 0.25 + 0.005)
            // To look at.
            let label = taps.count == 1 ? name : String(format: "%@-%.3f-%.3f", name, tap.x, tap.y)
            for (kind, m) in [("selected", plane.image), ("matted", EditRenderer.enlarged(matte.image, guide: pic))] {
                let tinted = CIImage(color: CIColor(red: 1, green: 0.2, blue: 0.6)).cropped(to: pic.extent)
                    .applyingFilter("CIBlendWithRedMask", parameters: [kCIInputBackgroundImageKey: pic, kCIInputMaskImageKey: m])
                try AutoSheetTests.write(try XCTUnwrap(EditRenderer.context.createCGImage(tinted, from: pic.extent, format: .RGBA8,
                                                                                           colorSpace: SRGB.space)),
                                         to: out.appendingPathComponent("\(label)-\(kind).jpg"))
            }
        }
    }

    #endif

    private func XCTUnwrapAsync<T>(_ value: @autoclosure () async throws -> T?) async throws -> T {
        let v = try await value()
        return try XCTUnwrap(v)
    }
}
