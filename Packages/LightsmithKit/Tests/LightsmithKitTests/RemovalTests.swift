import CoreImage
import CoreML
import XCTest
@testable import LightsmithKit

/// Removals (docs/REMOVE-PLAN.md, step 3): stored in the edit, filled with LaMa through the
/// model gate, put into the decode and matched to the light round them.
final class RemovalTests: XCTestCase {
    /// The zoomed-render fixture at 2400×1600: a bright square (8× round it) at x 1520–1760,
    /// y 480–680 (top-left origin) on stripes.
    private static func source() throws -> EditRenderer.Source {
        try ZoomedRenderTests.fixture(width: 2400, height: 1600)
    }

    /// The bright square marked at the reference size (1500×1000), a little wider than it.
    private static func area() -> MaskPlane {
        let (w, h) = (1500, 1000)
        var data = Data(count: w * h)
        data.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
            for y in 295..<430 { for x in 945..<1105 { b[y * w + x] = 255 } }
        }
        return MaskPlane(x: 0, y: 0, width: w, height: h, depth: .uint8, data: data)
    }

    /// The bright square's box in a full-resolution decode (Core Image's bottom-left origin).
    private static let square = CGRect(x: 1540, y: 1600 - 660, width: 200, height: 160)

    private func mean(_ image: CIImage, _ rect: CGRect) -> [Double] {
        let p = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
        return EditRenderer.rgbaFloats(p, bounds: p.extent, colorSpace: EditRenderer.linearSRGB).prefix(3).map(Double.init)
    }

    /// A file named `hash` that isn't here.
    private static func file(_ hash: String = "a", side: Int = 10) -> MaskFile {
        MaskFile(hash: hash, x: 0, y: 0, width: side, height: side, left: 0, top: 0, boxWidth: 1, boxHeight: 1)
    }

    /// A patch whose EXR is `hash` (not here), over a 2400 px wide decode.
    private static func patch(_ hash: String = "b", hole: MaskFile = file(), x: Int = 0, y: Int = 0,
                              ring: [Double] = [1, 1, 1], noise: EditSettings.Noise? = nil) -> RemovalPatch {
        RemovalPatch(hash: hash, hole: hole, x: x, y: y, side: 512, width: 2400, ring: ring, noise: noise)
    }

    private func filled(_ source: EditRenderer.Source) throws -> (EditSettings, RemovalFill.Made) {
        var s = EditSettings.unedited(source)
        let area = Self.area()
        guard let (file, png) = MaskFile.make(area) else { throw XCTSkip("no area file") }
        DrawnMasks.shared.add(file, png: png, plane: area)
        let made: RemovalFill.Made
        do { made = try RemovalFill.fill(source, settings: s, area: area) } catch is GatedModel.LoadFailed {
            let why = Result { try MLModel(contentsOf: BundledModel.compiled("LaMa512")) }
            throw XCTSkip("LaMa512 didn't load: \(why)")
        }
        s.removals = [Removal(kind: .brushed, area: file, patch: made.patch)]
        return (s, made)
    }

    func testAnEditWithRemovalsSavesAsVersion22AndReadsBack() throws {
        var s = EditSettings()
        XCTAssertLessThan(s.forStorage.version, EditSettings.removalsVersion)
        let file = Self.file()
        let patch = Self.patch(x: 1, y: 2, ring: [0.1, 0.2, 0.3], noise: EditSettings.Noise(luminance: 0.1, color: 0.5, sharpness: 0.9))
        s.removals = [Removal(kind: .object, area: file, patch: patch, shown: false)]
        XCTAssertEqual(s.forStorage.version, EditSettings.removalsVersion)
        let back = try XCTUnwrap(EditSettings.decode(try s.encoded()))
        XCTAssertEqual(back.removals, s.removals)
        XCTAssertTrue(back.differs(in: .removals, from: EditSettings()))
        XCTAssertFalse(back.differs(in: .light, from: { var o = back; o.removals = []; return o }()))
    }

    func testOnlyShownFilledRemovalsChangeTheDecode() throws {
        let file = Self.file()
        let patch = Self.patch(x: 1, y: 2)
        let plain = EditSettings()
        var s = plain
        s.removals = [Removal(kind: .object, area: file)]
        XCTAssertTrue(s.sameDecode(as: plain), "not filled yet")
        XCTAssertEqual(MeasurementKey(decodedWith: s), MeasurementKey(decodedWith: plain))
        s.removals[0].patch = patch
        XCTAssertFalse(s.sameDecode(as: plain))
        XCTAssertFalse(MeasurementKey(decodedWith: plain).matches(s))
        s.removals[0].shown = false
        XCTAssertTrue(s.sameDecode(as: plain), "hidden")
        XCTAssertEqual(s.activeDrawnFiles, [])
        XCTAssertEqual(s.drawnFiles, [file, file])
    }

    func testANoiseChangeAsksForTheFillAgain() {
        let file = Self.file()
        let noise = EditSettings.Noise(luminance: 0.4, color: 0.76, sharpness: 0.69)
        let r = Removal(kind: .brushed, area: file, patch: Self.patch(noise: noise))
        XCTAssertFalse(r.needsFillAgain(noise: noise))
        XCTAssertTrue(r.needsFillAgain(noise: EditSettings.Noise(luminance: 0, color: 0, sharpness: 0.9)))
        XCTAssertFalse(Removal(kind: .brushed, area: file).needsFillAgain(noise: nil), "nothing filled yet")
    }

    /// A heavy call inside the fill's heavy turn is metered but doesn't wait for the turn again.
    func testAHeavyTurnNests() {
        let done = expectation(description: "nested heavy run returns")
        DispatchQueue.global().async {
            let v = ModelGate.run("outer test", .heavy) { ModelGate.run("inner test", .heavy) { 7 } }
            XCTAssertEqual(v, 7)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    /// The fill takes the bright square out: in the decode it's then about as bright as round it.
    /// It goes through the gate as one heavy call with the model's inside it.
    func testTheFillTakesOutTheBrightSquare() throws {
        let source = try Self.source()
        ModelGate.resetStats()
        let (s, made) = try filled(source)
        XCTAssertEqual(made.patch.side, 512)
        XCTAssertNotNil(ModelGate.stats["LaMa512 fill"])
        XCTAssertNotNil(ModelGate.stats["LaMa512"])

        let plain = try EditRenderer.decode(source, settings: EditSettings.unedited(source))
        let removed = try EditRenderer.decode(source, settings: s)
        // Beside it, at the same height (the fixture's tint changes with height), outside the crop's hole.
        let round = mean(plain, Self.square.offsetBy(dx: -260, dy: 0))
        let was = mean(plain, Self.square), now = mean(removed, Self.square)
        for c in 0..<3 {
            XCTAssertGreaterThan(was[c], 2 * round[c], "the square was bright")
            XCTAssertLessThan(now[c], 1.5 * round[c], "the square's gone")
            XCTAssertGreaterThan(now[c], 0.5 * round[c], "filled like round it, not dark")
        }
        // Outside the crop, nothing changed.
        let far = CGRect(x: 100, y: 100, width: 300, height: 300)
        XCTAssertEqual(mean(removed, far), mean(plain, far))
        // The EXR reads back at the model's size.
        let stored = try XCTUnwrap(RemovalPatches.shared.image(made.patch.hash))
        XCTAssertEqual(stored.extent.size, CGSize(width: 512, height: 512))
    }

    /// At the settings it was filled at, the patch's gain is 1: the ring measured on the small
    /// decode is the ring measured for the fill.
    func testThePatchsGainIsOneAsFilled() throws {
        let source = try Self.source()
        let (s, _) = try filled(source)
        let g = try XCTUnwrap(RemovalPatches.shared.gains(source, settings: s)[XCTUnwrap(s.removals[0].patch).hash])
        for c in 0..<3 { XCTAssertEqual(g[c], 1, accuracy: 0.02, "channel \(c)") }
    }

    /// After a white-balance change, the patch moves with the light round it: each channel's
    /// ratio inside the square, now over before, is the ring's.
    func testThePatchFollowsAWhiteBalanceChange() throws {
        let source = try Self.source()
        let (s0, _) = try filled(source)
        var s1 = s0
        s1.temperature = source.kelvin(miredOffset: 40)
        s1.tint = source.asShotTint + 20
        s1.exposure += 0.5
        let d0 = try EditRenderer.decode(source, settings: s0), d1 = try EditRenderer.decode(source, settings: s1)
        let ring = Self.square.insetBy(dx: -200, dy: -200)
        let in0 = mean(d0, Self.square), in1 = mean(d1, Self.square)
        let r0 = mean(d0, ring), r1 = mean(d1, ring)
        for c in 0..<3 {
            let inside = in1[c] / in0[c], round = r1[c] / r0[c]
            XCTAssertEqual(inside, round, accuracy: 0.03 * round, "channel \(c): inside ×\(inside), round it ×\(round)")
        }
    }

    /// On photos under LIGHTSMITH_RAF_DIR (LIGHTSMITH_ONLY, else the spike's three): each mask of
    /// tools/migan/masks.json (polygons on the 1500 px reference picture) filled, timed and metered
    /// through the gate. Writes the crop before and after to build/remove-kit/ to look at.
    func testFillsOnPhotos() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardized
        let masks = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("tools/migan/masks.json"))) as? [String: Any])
        let env = ProcessInfo.processInfo.environment
        let names = env["LIGHTSMITH_ONLY"]?.split(separator: ",").map(String.init) ?? ["DSCF4887", "DSCF3213", "DSCF4489", "DSCF2440", "DSCF2440-alarm"]
        let rafs = try AutoReference.rafsUnderFolder()
        let out = root.appendingPathComponent("build/remove-kit")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for name in names {
            guard let spec = masks[name] as? [String: Any], let polygons = spec["polygons"] as? [[[Double]]],
                  let url = rafs.first(where: { $0.deletingPathExtension().lastPathComponent == String(name.prefix(8)) }) else { continue }
            let source = try EditRenderer.Source(url: url)
            let picture = try PhotoReading(reference: source).picture
            let (w, h) = (picture.width, picture.height)
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.setFillColor(gray: 1, alpha: 1)
            for poly in polygons {
                ctx.beginPath()
                for (i, pt) in poly.enumerated() {
                    let p = CGPoint(x: pt[0], y: Double(h) - pt[1])  // the context's origin is bottom-left
                    if i == 0 { ctx.move(to: p) } else { ctx.addLine(to: p) }
                }
                ctx.closePath()
                ctx.fillPath()
            }
            let area = MaskPlane(x: 0, y: 0, width: w, height: h, depth: .uint8,
                                 data: Data(bytes: ctx.data!, count: w * h))
            var s = EditSettings.unedited(source)
            ModelGate.resetStats()
            let t0 = Date()
            let made = try RemovalFill.fill(source, settings: s, area: area)
            let took = Date().timeIntervalSince(t0)
            print(String(format: "\(name): crop %d px, fill %.2f s; ", made.patch.side, took)
                  + "gate: fill \(ModelGate.stats["LaMa512 fill"].map(String.init(describing:)) ?? "-"); "
                  + "model \(ModelGate.stats["LaMa512"].map(String.init(describing:)) ?? "-"); EXR \(made.exr.count / 1024) KB")
            let plain = try EditRenderer.render(source, settings: s)
            guard let file = MaskFile.make(area)?.0 else { continue }
            s.removals = [Removal(kind: .brushed, area: file, patch: made.patch)]
            let removed = try EditRenderer.render(source, settings: s)
            let crop = made.patch.rect(in: plain.extent)
            for c in 0..<3 { XCTAssertTrue(mean(removed, crop)[c].isFinite, "\(name): the render in the crop") }
            for (image, tag) in [(plain, "before"), (removed, "after")] {
                try EditRenderer.context.writeJPEGRepresentation(of: image.cropped(to: crop), to: out.appendingPathComponent("\(name)-\(tag).jpg"),
                                                                 colorSpace: SRGB.space)
            }
        }
    }

    /// Masks after a removal are kept by its shown fills, in order; none without; and every
    /// device's copy of the photo keeps every set measured, the same record for a set.
    func testMasksAfterRemovalsAreKeptByTheirFills() {
        var s = EditSettings()
        XCTAssertNil(s.removalMasksKey)
        s.removals = [Removal(kind: .object, area: Self.file(), patch: Self.patch("p1")),
                      Removal(kind: .brushed, area: Self.file(), patch: nil),
                      Removal(kind: .object, area: Self.file(), patch: Self.patch("p2"))]
        XCTAssertEqual(s.removalMasksKey, "p1+p2")
        s.toggleRemovalShown(id: s.removals[0].id)
        XCTAssertEqual(s.removalMasksKey, "p2")

        let base = LibraryPhotoItem(key: "k", name: "DSCF1", captureDate: nil, moment: nil,
                              original: Original(fileName: "DSCF1.RAF", kind: .raf, size: 1), mainVariant: UUID(),
                              modified: Stamp(date: Date(timeIntervalSince1970: 5), device: DeviceID(name: "x")))
        var a = base, b = base
        a.removalMeasurements = ["1 p1": "b.json", "1 p2": "c.json"]
        b.removalMeasurements = ["1 p1": "a.json"]
        XCTAssertEqual(a.filled(from: [b]).removalMeasurements, ["1 p1": "a.json", "1 p2": "c.json"])
        XCTAssertEqual(b.filled(from: [a]).removalMeasurements, ["1 p1": "a.json", "1 p2": "c.json"])
        XCTAssertNil(base.filled(from: [base]).removalMeasurements)
    }

    /// A person removed (docs/REMOVE-PLAN.md, "Masks after a removal"): the masks measured again
    /// with the fill in no longer find them. Vision's person, widened as an object's area is,
    /// filled. RAF from LIGHTSMITH_TEST_RAF, with people that aren't most of the frame (DSCF0934).
    func testARemovedPersonIsOutOfTheMasks() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
        let source = try EditRenderer.Source(url: url)
        let before = try EditMasks.measure(source)
        let people = try XCTUnwrap(before.people, "no person in the photo")
        let widened = people.person.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 8]).cropped(to: people.person.extent)
        var area = try XCTUnwrap(MaskPlane.eightBit(widened))
        area.data = Data(area.data.map { $0 > 20 ? 255 : 0 })
        let (file, png) = try XCTUnwrap(MaskFile.make(area))
        DrawnMasks.shared.add(file, png: png, plane: area)
        var s = EditSettings.unedited(source)
        let made: RemovalFill.Made
        do { made = try RemovalFill.fill(source, settings: s, area: area) } catch is GatedModel.LoadFailed {
            throw XCTSkip("LaMa512 didn't load")
        }
        s.removals = [Removal(kind: .object, area: file, patch: made.patch)]
        XCTAssertTrue(s.removalFilesHere)

        let t0 = Date()
        let after = try EditMasks.measure(source, removals: s.renderedRemovals)
        let was = people.personCoverage, now = after.people?.personCoverage ?? 0
        print(String(format: "\(url.lastPathComponent): person %.2f%% before, %.2f%% after (measured in %.2f s); subject %.2f%% → %.2f%%; faces %d → %d",
                     was * 100, now * 100, Date().timeIntervalSince(t0), (before.subject?.coverage ?? 0) * 100,
                     (after.subject?.coverage ?? 0) * 100, before.faces?.faces.count ?? 0, after.faces?.faces.count ?? 0))
        XCTAssertLessThan(now, was * 0.25, "the person is still found")
        XCTAssertNil(after.sceneError)
        // Saved with the removals' decode as its key, and read back as measured.
        let (record, files) = try XCTUnwrap(PhotoMeasurements.make(after, of: source, device: "d", removals: s.renderedRemovals))
        XCTAssertEqual(record.measured.key.removals, [made.patch.hash])
        let back = try XCTUnwrap(record.masks(files: { files[$0] }))
        XCTAssertEqual(back.people?.personCoverage, after.people?.personCoverage)
    }

    /// A removal whose fill isn't here (not loaded yet) is left out of the decode.
    func testAFillNotHereIsLeftOut() throws {
        let source = try Self.source()
        let file = Self.file("nothing-here", side: 512)
        var s = EditSettings.unedited(source)
        s.removals = [Removal(kind: .object, area: file, patch: Self.patch("nothing-here", hole: file))]
        let plain = try EditRenderer.decode(source, settings: EditSettings.unedited(source))
        let r = CGRect(x: 0, y: 1600 - 512, width: 512, height: 512)
        XCTAssertEqual(mean(try EditRenderer.decode(source, settings: s), r), mean(plain, r))
    }

    /// A fill that comes after the editor's preview was decoded without it (fetched from the
    /// store: not on this device) is in the next render: the held decode isn't reused.
    func testAFillThatComesLaterIsInTheNextRender() throws {
        let source = try Self.source()
        var (s, made) = try filled(source)
        // The same fill under a name not here yet, as one whose file is still being fetched.
        let late = "late-\(UUID().uuidString)"
        s.removals[0].patch?.hash = late
        let engine = PhotoEngine(reading: PhotoReading(reference: source), previewLongEdge: 2400)
        let request = PhotoEngine.RenderRequest(settings: s, scopes: false)
        let before = try XCTUnwrap(engine.render(request))
        XCTAssertEqual(engine.decodes, 1)
        let beside = Self.square.offsetBy(dx: -260, dy: 0)
        func green(_ r: PhotoEngine.RenderResult, _ rect: CGRect) -> Double { mean(CIImage(cgImage: r.image), rect)[1] }
        XCTAssertGreaterThan(green(before, Self.square), 1.2 * green(before, beside), "the square, the fill not here")

        XCTAssertTrue(RemovalPatches.shared.add(late, exr: made.exr))
        let after = try XCTUnwrap(engine.render(request))
        XCTAssertEqual(engine.decodes, 2, "decoded again with the fill")
        XCTAssertLessThan(abs(green(after, Self.square) - green(after, beside)),
                          abs(green(before, Self.square) - green(before, beside)) / 2, "the square taken out")
        _ = try XCTUnwrap(engine.render(request))
        XCTAssertEqual(engine.decodes, 2, "and held again")
    }

    /// What's marked: the object's selection and the brush's pixels together, a new file; one
    /// alone is its own file; nothing, no area and no tint.
    func testADraftsAreaIsTheObjectAndTheBrushTogether() throws {
        func plane(_ value: (Int, Int) -> UInt8) -> MaskPlane {
            MaskPlane(x: 0, y: 0, width: 20, height: 10, depth: .uint8,
                      data: Data((0..<200).map { value($0 % 20, $0 / 20) }))
        }
        let object = try XCTUnwrap(DrawnMasks.shared.keep(plane { x, _ in x < 8 ? 255 : 0 })).file
        let brushed = try XCTUnwrap(DrawnMasks.shared.keep(plane { x, y in x >= 6 && y < 4 ? 200 : 0 })).file

        var draft = RemovalDraft()
        XCTAssertTrue(draft.isEmpty)
        XCTAssertNil(draft.area())
        XCTAssertNil(draft.overlay)

        draft.brush = MaskBrush(file: brushed)
        let alone = try XCTUnwrap(draft.area())
        XCTAssertEqual(alone.file, brushed)
        XCTAssertNil(alone.png)
        XCTAssertEqual(draft.kind, .brushed)

        draft.selected.file = object
        let both = try XCTUnwrap(draft.area())
        XCTAssertEqual(draft.kind, .object)
        XCTAssertNotNil(both.png)
        XCTAssertNotEqual(both.file, object)
        XCTAssertEqual(both.plane.data[0], 255)          // the object's
        XCTAssertEqual(both.plane.data[7], 255)          // both: the larger
        XCTAssertEqual(both.plane.data[10], 200)         // the brush's
        XCTAssertEqual(both.plane.data[5 * 20 + 10], 0)  // neither
        XCTAssertEqual(DrawnMasks.shared.plane(both.file)?.data, both.plane.data)
        XCTAssertEqual(draft.overlay, draft.overlay, "the same overlay from render to render")
        XCTAssertEqual(draft.overlay?.removing, true)
    }

    /// A removal selected in Remove's list: its share of the photo, and its area's edge as a line
    /// (the fill shows through: nothing inside it or far outside it is drawn over).
    func testASelectedRemovalsCoverageAndOutline() throws {
        let (w, h) = (300, 200)
        let plane = MaskPlane(x: 0, y: 0, width: w, height: h, depth: .uint8,
                              data: Data((0..<(w * h)).map { $0 % w < 75 ? 255 : 0 }))
        let file = try XCTUnwrap(DrawnMasks.shared.keep(plane)).file
        let removal = Removal(kind: .brushed, area: file)
        XCTAssertEqual(try XCTUnwrap(removal.coverage), 0.25, accuracy: 0.001)
        XCTAssertEqual(removal.coverageText, "25%")

        let overlay = MaskOverlay(outlining: removal)
        XCTAssertTrue(overlay.outlining)
        XCTAssertFalse(overlay.removing)
        let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let tint = try XCTUnwrap(overlay.tint(.unmeasured, guide: guide))
        func alpha(_ x: Int) -> Double {
            let rect = CGRect(x: x, y: h / 2, width: 1, height: 1)
            return Double(EditRenderer.rgbaFloats(tint, bounds: rect, colorSpace: EditRenderer.linearSRGB)[3])
        }
        XCTAssertEqual(alpha(30), 0, accuracy: 0.01, "inside: the fill shows")
        XCTAssertGreaterThan(alpha(76), 0.5, "the line just outside the edge")
        XCTAssertEqual(alpha(200), 0, accuracy: 0.01, "far outside: nothing")
    }
}
