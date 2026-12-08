@testable import FujiDropKit
import CoreImage
import XCTest

/// Baked masks (docs/MASKS-PLAN.md M4): scene masks fitted once to the reference decode and
/// saved; renders lay them as they are at the reference size and upsample them once above it;
/// drag frames fit and upsample nothing; records from before M4 are baked and saved again.
final class BakedMasksTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("BakedMasksTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    /// A RAW larger than the reference size (1500 × 1000 of 2400 × 1600), and hand-made masks
    /// over its reference decode, baked, the sky matted (at 1500 too: never under the reference size).
    private func fixture(width: Int = 2400, height: Int = 1600) throws -> (source: EditRenderer.Source, decoded: CIImage, masks: EditMasks) {
        let source = try ZoomedRenderTests.fixture(width: width, height: height)
        let decoded = try PhotoReading(reference: source).decoded
        return (source, decoded, PhotoMeasurementsTests.masks(source).baking(reference: decoded, half: {
            try? ReferenceDecode.mattingDecode(source)
        }))
    }

    private static func floats(_ image: CIImage, _ rect: CGRect) -> [Float] {
        EditRenderer.rgbaFloats(image, bounds: rect, colorSpace: nil).enumerated().compactMap { $0.offset % 4 == 0 ? $0.element : nil }
    }

    private var fitted: Int { EditRenderer.masksFitted.load(ordering: .relaxed) }
    private var upsampled: Int { EditRenderer.masksUpsampled.load(ordering: .relaxed) }

    /// The bake is the mask a render at the reference size fitted (to the 8-bit level), at that
    /// size; at that size, masks are laid as they are.
    func testBakedMasksAreTheFittedMasksAtTheReferenceSize() throws {
        let (source, decoded, baked) = try fixture()
        let unbaked = PhotoMeasurementsTests.masks(source)
        XCTAssertTrue(unbaked.needsBaking)
        XCTAssertFalse(baked.needsBaking)
        XCTAssertEqual(baked.baked[.sky]?.extent, decoded.extent)
        XCTAssertEqual(decoded.extent.size, CGSize(width: 1500, height: 1000))

        let guide = EditRenderer.maskGuide(decoded)
        let live = try XCTUnwrap(EditRenderer.MaskResolver(masks: unbaked, guide: guide).mask(.sky))
        XCTAssertNotNil(baked.matted[.sky], "the sky matted too")
        var bakedOnly = baked
        bakedOnly.matted = [:]
        let fromBaked = try XCTUnwrap(EditRenderer.MaskResolver(masks: bakedOnly, guide: guide).mask(.sky))
        let resolver = EditRenderer.MaskResolver(masks: baked, guide: guide)
        let a = Self.floats(live, decoded.extent), b = Self.floats(fromBaked, decoded.extent)
        let worst = zip(a, b).map { abs($0 - $1) }.max() ?? 1
        XCTAssertLessThanOrEqual(worst, 1.01 / 255, "the bake is the fit, 8-bit")
        XCTAssertGreaterThan(b.max() ?? 0, 0.5)
        XCTAssertTrue(resolver.mask(.subject) === baked.subject?.subject, "laid as it is")
        XCTAssertTrue(resolver.mask(.skin) === baked.people?.skin)
    }

    /// A render from baked masks fits none; above the reference size it upsamples each once.
    /// Masks saved before M4 are fitted, as then.
    func testRendersFitNoBakedMask() throws {
        let (source, decoded, baked) = try fixture()
        var s = EditSettings.unedited(source)
        (s[.sky].exposure, s[.person].exposure) = (-0.5, 0.3)

        var (f, u) = (fitted, upsampled)
        _ = try EditRenderer.render(source, settings: s, masks: baked)
        XCTAssertEqual(fitted - f, 0)
        XCTAssertEqual(upsampled - u, 2, "the person and the sky, once each (the sky takes the person out)")

        (f, u) = (fitted, upsampled)
        _ = try EditRenderer.render(source, decoded: decoded, settings: s, masks: baked)
        XCTAssertEqual([fitted - f, upsampled - u], [0, 0], "at the reference size: as they are")

        (f, u) = (fitted, upsampled)
        _ = try EditRenderer.render(source, settings: s, masks: PhotoMeasurementsTests.masks(source))
        XCTAssertEqual(fitted - f, 1, "not baked: fitted")
    }

    /// While Exposure drags, frames lay the masks held with the decode: nothing fitted or
    /// upsampled per frame (docs/MASKS-PLAN.md, Rendering performance 1).
    func testDragFramesFitNothing() throws {
        let (source, _, baked) = try fixture()
        var s = EditSettings.unedited(source)
        (s[.sky].exposure, s[.person].exposure, s[.subject].warmth) = (-0.5, 0.3, 0.2)
        for edge in [2400.0, 1500] {
            let engine = PhotoEngine(reading: PhotoReading(reference: source), previewLongEdge: edge)
            XCTAssertNotNil(engine.render(.init(settings: s, masks: baked, scopes: false)))
            let (f, u) = (fitted, upsampled)
            for step in 1...3 {
                var drag = s
                drag.exposure += 0.2 * Double(step)
                drag.temperature = source.temperature(atSlider: 0.1 * Double(step))
                XCTAssertNotNil(engine.render(.init(settings: drag, quality: .interactive, allowDecode: false, masks: baked, scopes: false)))
            }
            XCTAssertEqual([fitted - f, upsampled - u], [0, 0], "drag frames at \(edge) px")
        }
    }

    /// A drag frame that needs a mask not yet held makes it for itself only: the exact render
    /// after it doesn't take a mask made over the drag's approximation.
    func testDragFramesHoldNothingNew() throws {
        let (source, _, baked) = try fixture()
        let engine = PhotoEngine(reading: PhotoReading(reference: source), previewLongEdge: 2400)
        let s = EditSettings.unedited(source)
        XCTAssertNotNil(engine.render(.init(settings: s, masks: baked, scopes: false)))
        let held = engine.previewMapsMade
        var drag = s
        (drag.exposure, drag[.sky].exposure) = (0.3, -0.5)
        let u = upsampled
        XCTAssertNotNil(engine.render(.init(settings: drag, quality: .interactive, allowDecode: false, masks: baked, scopes: false)))
        XCTAssertGreaterThan(upsampled - u, 0, "made for the frame")
        XCTAssertEqual(engine.previewMapsMade, held, "and not held")
    }

    /// A record from before M4: an export bakes its masks over the reference decode and saves the
    /// record again, the same generation, baked; every device prefers the baked one.
    func testOlderRecordsAreBakedAndSaved() async throws {
        let source = try ZoomedRenderTests.fixture(width: 2400, height: 1600)
        let library = try KeepersLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("catalog"),
                                         device: DeviceID(name: "iPhone"), now: clock.read)
        let key = "DSCF9.DNG-1"
        _ = try await library.keep(KeepRequest(key: key, name: "DSCF9", captureDate: clock.now.addingTimeInterval(-3600),
                                               original: source.url, kind: .dng, settings: EditSettings(), variantName: "Auto"))
        let (old, files) = try XCTUnwrap(PhotoMeasurements.make(PhotoMeasurementsTests.masks(source), of: source, device: "a"))
        XCTAssertFalse(old.baked)
        let oldRef = await library.recordMeasurements(old, files: files, of: key)
        XCTAssertEqual(oldRef?.baked, false)

        // Opening it in an editor: the reading gets them baked (not saved yet).
        let reading = PhotoReading(reference: source)
        let used = await library.useSavedMasks(of: key, in: reading)
        XCTAssertTrue(used)
        XCTAssertFalse(try reading.masks.needsBaking)
        let notYet = await library.item(key)?.measurements
        XCTAssertEqual(notYet, oldRef)

        // A background preview render: baked and saved.
        let forExport = await library.masks(of: key, original: source.url, background: true)
        let masks = try XCTUnwrap(forExport)
        XCTAssertFalse(masks.needsBaking)
        let item = await library.item(key)
        let ref = try XCTUnwrap(item?.measurements)
        XCTAssertEqual(ref.baked, true)
        XCTAssertEqual(ref.generation, old.generation)
        XCTAssertNotEqual(ref.file, oldRef?.file)
        let read = await library.savedMasks(of: key)
        let saved = try XCTUnwrap(read)
        XCTAssertTrue(saved.measurements.baked)
        XCTAssertFalse(saved.masks.needsBaking)
        XCTAssertEqual(saved.masks.baked[.sky].flatMap { MaskPlane($0, depth: .uint8) },
                       masks.baked[.sky].flatMap { MaskPlane($0, depth: .uint8) })
        XCTAssertEqual(saved.measurements.masks.filter { !EditMasks.Snapshot.isMade($0.key) }, old.masks, "the same masks")
        XCTAssertNotNil(saved.measurements.masks["matted.scene.sky"])
        XCTAssertEqual(ref.bakeVersion, EditMasks.bakeVersion)

        let unbaked = try XCTUnwrap(oldRef)
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(unbaked, ref), ref)
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(ref, unbaked), ref)
        var later = unbaked
        later.generation += 1
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(ref, later), later, "a Regenerate still wins")
        var otherDevice = ref
        (otherDevice.made, otherDevice.device) = (ref.made.addingTimeInterval(60), "b")
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(otherDevice, unbaked), unbaked,
                       "baking never beats the first measured: they're other masks")
    }

    /// Regenerating every scene group of a record from before M4 leaves it baked, People or not.
    func testRegeneratingTheSceneBakesTheRecord() throws {
        let (source, _, baked) = try fixture()
        let (old, _) = try XCTUnwrap(PhotoMeasurements.make(PhotoMeasurementsTests.masks(source), of: source, device: "a"))
        let (fresh, _) = try XCTUnwrap(PhotoMeasurements.make(baked, of: source, generation: 2, device: "a"))
        XCTAssertFalse(old.baked)
        XCTAssertTrue(old.regenerating(["scene.sky"], from: fresh).baked)
        XCTAssertFalse(old.regenerating(["people"], from: fresh).baked)
    }

    /// The bright areas are matted over the reference decode at half the long edge (1800 × 1200 of
    /// 3600 × 2400), saved at that size, and enlarged plainly to the picture a render lays them
    /// over; regions keep their baked mask at the reference size. Matting doesn't change the bake.
    func testBrightAreasAreMattedAtHalfSize() throws {
        let (source, decoded, baked) = try fixture(width: 3600, height: 2400)
        let matted = try XCTUnwrap(baked.matted[.sky])
        XCTAssertEqual(matted.extent.size, CGSize(width: 1800, height: 1200))
        XCTAssertEqual(baked.baked[.sky]?.extent, decoded.extent)
        let plain = PhotoMeasurementsTests.masks(source).baking(reference: decoded, half: { nil })
        XCTAssertEqual(plain.baked[.sky].flatMap { MaskPlane($0, depth: .uint8) }, baked.baked[.sky].flatMap { MaskPlane($0, depth: .uint8) })
        XCTAssertTrue(plain.matted.isEmpty, "nothing matted without the half-size decode")
        XCTAssertTrue(plain.needsBaking)

        let (record, files) = try XCTUnwrap(PhotoMeasurements.make(baked, of: source, device: "a"))
        XCTAssertTrue(record.isBaked)
        let restored = try XCTUnwrap(record.masks(files: { files[$0] }))
        XCTAssertEqual(restored.matted[.sky].flatMap { MaskPlane($0, depth: .uint8) }, MaskPlane(matted, depth: .uint8))
        XCTAssertFalse(restored.needsBaking)

        // Laid over the full-size picture and the reference one: the matted mask, scaled.
        for guide in [EditRenderer.maskGuide(decoded), EditRenderer.maskGuide(try EditRenderer.decode(source, settings: EditSettings()))] {
            let sky = try XCTUnwrap(EditRenderer.MaskResolver(masks: restored, guide: guide).mask(.sky))
            XCTAssertEqual(sky.extent, guide.extent)
            let e = guide.extent
            let enlarged = EditRenderer.heldEnlarged(matted, guide: guide)
            let a = Self.floats(sky, e), b = Self.floats(enlarged, e)
            // The person is taken out of the sky at render.
            let person = Self.floats(EditRenderer.heldMask(restored.people!.person, guide: guide), e)
            let worst = zip(zip(a, b), person).map { abs($0.0 - $0.1 * (1 - $1)) }.max() ?? 1
            XCTAssertLessThan(worst, 0.002, "at \(Int(e.width)) px")
        }
    }

    /// A layer with steps on a matted mask (half size) held with a render's maps is the same as
    /// made afresh, at the reference size and over the full-size picture; a new Choke replaces
    /// the held map rather than adding one.
    func testStepsOnAMattedMaskHoldAlike() throws {
        let (source, decoded, baked) = try fixture(width: 3600, height: 2400)
        var layer = MaskLayer(.sky)
        layer.steps = MaskSteps(choke: 0.5, feather: 0.3)
        for picture in [decoded, try EditRenderer.decode(source, settings: EditSettings())] {
            let guide = EditRenderer.maskGuide(picture), e = guide.extent
            let fresh = try XCTUnwrap(EditRenderer.MaskResolver(masks: baked, guide: guide).mask(layer))
            let maps = HeldMaps(rect: e)
            let held = try XCTUnwrap(EditRenderer.$heldMaps.withValue(maps) { EditRenderer.MaskResolver(masks: baked, guide: guide).mask(layer) })
            let worst = zip(Self.floats(fresh, e), Self.floats(held, e)).map { abs($0 - $1) }.max() ?? 1
            XCTAssertLessThanOrEqual(worst, 1.5 / 255, "at \(Int(e.width)) px: held at 8 bits")
            let count = maps.held.count
            var more = layer
            more.steps.choke = -0.5
            _ = EditRenderer.$heldMaps.withValue(maps) { EditRenderer.MaskResolver(masks: baked, guide: guide).mask(more) }
            XCTAssertEqual(maps.held.count, count, "replaced, not added")
            // A second layer on the Sky keeps its own map.
            var second = MaskLayer(id: UUID(), mask: AutoMaskRef(.sky))
            second.steps.feather = 0.6
            _ = EditRenderer.$heldMaps.withValue(maps) { EditRenderer.MaskResolver(masks: baked, guide: guide).mask(second) }
            XCTAssertEqual(maps.held.count, count + 1, "one per layer")
        }
    }

    /// A record baked by M4a (no `bakeVersion`) is baked again: read, it has no baked Sky (the
    /// only baked mask that bake changed; the others are kept, an earlier version's Sky goes too),
    /// which is made again from the saved grid with the bright areas matted, and the record saved
    /// over it; the same masks otherwise.
    func testAnEarlierBakeIsBakedAgain() async throws {
        let source = try ZoomedRenderTests.fixture(width: 2400, height: 1600)
        let library = try KeepersLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("catalog"),
                                         device: DeviceID(name: "iPhone"), now: clock.read)
        let key = "DSCF9.DNG-1"
        _ = try await library.keep(KeepRequest(key: key, name: "DSCF9", captureDate: clock.now.addingTimeInterval(-3600),
                                               original: source.url, kind: .dng, settings: EditSettings(), variantName: "Auto"))
        let decoded = try PhotoReading(reference: source).decoded
        let m4a = PhotoMeasurementsTests.masks(source).baking(reference: decoded, half: { nil })
        var (old, files) = try XCTUnwrap(PhotoMeasurements.make(m4a, of: source, device: "a"))
        (old.baked, old.bakeVersion) = (true, nil)
        // A matted file an app from before them kept through a Regenerate.
        old.masks["matted.scene.sky"] = old.masks["baked.scene.sky"]
        old.earlier["scene.sky"] = .init(version: 1, measured: old.measured.only("scene.sky"), masks: old.masks.inGroup("scene.sky"))
        XCTAssertFalse(old.isBaked)
        let decoded1 = try LibraryCoding.decoder().decode(PhotoMeasurements.self, from: LibraryCoding.encoder().encode(old))
        XCTAssertNil(decoded1.masks["baked.scene.sky"], "an earlier bake's Sky is left out")
        XCTAssertNil(decoded1.masks["matted.scene.sky"], "and its matted masks")
        XCTAssertNil(decoded1.earlier["scene.sky"]?.masks["baked.scene.sky"], "an earlier version's too")
        XCTAssertNotNil(decoded1.earlier["scene.sky"]?.masks["scene.sky"])
        XCTAssertFalse(decoded1.isBaked)
        XCTAssertTrue(try XCTUnwrap(decoded1.masks(files: { files[$0] })).needsBaking)
        let recorded = await library.recordMeasurements(old, files: files, of: key)
        let oldRef = try XCTUnwrap(recorded)
        XCTAssertFalse(oldRef.isBaked)

        let forExport = await library.masks(of: key, original: source.url, background: true)
        let masks = try XCTUnwrap(forExport)
        XCTAssertFalse(masks.needsBaking)
        XCTAssertNotNil(masks.matted[.sky])
        let item = await library.item(key)
        let ref = try XCTUnwrap(item?.measurements)
        XCTAssertTrue(ref.isBaked)
        XCTAssertEqual(ref.generation, old.generation)
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(oldRef, ref), ref, "the later bake wins")
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(ref, oldRef), ref)
        let read = await library.savedMasks(of: key)
        let saved = try XCTUnwrap(read)
        XCTAssertEqual(saved.measurements.masks.filter { !EditMasks.Snapshot.isMade($0.key) },
                       old.masks.filter { !EditMasks.Snapshot.isMade($0.key) }, "the same masks")
        XCTAssertNotNil(saved.measurements.masks["matted.scene.sky"])
    }

    /// A real photo: every found scene group baked at the reference size, saved, and rendered
    /// from the saved files (a second device) to the same pixels. RAF from FUJIDROP_TEST_RAF.
    func testARealPhotosMasksAreBakedAndRenderAsSaved() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set FUJIDROP_TEST_RAF.") }
        let source = try EditRenderer.Source(url: url)
        let reading = PhotoReading(reference: source)
        let masks = try reading.masks, decoded = try reading.decoded
        let scene = try XCTUnwrap(masks.scene)
        let found = Set(scene.maps.keys.filter(scene.has))
        XCTAssertFalse(found.isEmpty)
        XCTAssertEqual(Set(masks.baked.keys), found)
        for (_, image) in masks.baked { XCTAssertEqual(image.extent, decoded.extent) }

        let (record, files) = try XCTUnwrap(PhotoMeasurements.make(masks, of: source, device: "a"))
        XCTAssertTrue(record.baked)
        XCTAssertEqual(record.masks.keys.filter { $0.hasPrefix("baked.scene.") }.count, found.count)
        let restored = try XCTUnwrap(record.masks(files: { files[$0] }))
        XCTAssertFalse(restored.needsBaking)
        for (g, m) in masks.matted { XCTAssertEqual(MaskPlane(m, depth: .uint8), restored.matted[g].flatMap { MaskPlane($0, depth: .uint8) }, "matted \(g)") }
        for (g, m) in masks.baked { XCTAssertEqual(MaskPlane(m, depth: .uint8), restored.baked[g].flatMap { MaskPlane($0, depth: .uint8) }, "baked \(g)") }

        var s = EditSettings.unedited(source)
        (s[.sky].exposure, s[.subject].exposure, s.faceSkin) = (-0.5, 0.3, 0.4)
        for group in found { if let region = MaskRegion.allCases.first(where: { $0.sceneGroup == group }) { s[region].warmth = 0.2 } }
        let analysis = try reading.analysis
        func render(_ m: EditMasks) -> [UInt8] {
            RenderCostProbeTests.draw(EditRenderer.finish(decoded, settings: s, analysis: analysis, masks: m, noiseISO: source.noiseISO),
                                      decoded.extent.integral)
        }
        XCTAssertEqual(render(masks), render(restored), "rendered from the saved files")

        var plain = masks
        (plain.baked, plain.matted) = ([:], [:])
        let start = Date()
        _ = plain.baking(reference: decoded, half: { try? ReferenceDecode.mattingDecode(source) })
        func kb(_ prefix: String) -> Int {
            record.masks.filter { $0.key.hasPrefix(prefix) }.compactMap { files[$0.value.fileName]?.count }.reduce(0, +) / 1024
        }
        print(String(format: "BAKED %@: %d scene masks baked, %d matted, in %.2f s; %d KB, matted %d KB as PNG", url.lastPathComponent,
                     found.count, masks.matted.count, Date().timeIntervalSince(start), kb("baked."), kb("matted.")))
    }
}
