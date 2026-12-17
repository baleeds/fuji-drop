@testable import LightsmithKit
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
    /// over its reference decode, baked, the sky matted (at 1500 too: never under the reference
    /// size), the Subject's matte its mask as laid (`stand`: the model isn't run here).
    private func fixture(width: Int = 2400, height: Int = 1600) throws -> (source: EditRenderer.Source, decoded: CIImage, masks: EditMasks) {
        let source = try ZoomedRenderTests.fixture(width: width, height: height)
        let decoded = try PhotoReading(reference: source).decoded
        return (source, decoded, PhotoMeasurementsTests.masks(source).baking(reference: decoded, half: {
            try? ReferenceDecode.mattingDecode(source)
        }, matte: Self.stand))
    }

    /// A stand-in for the matting model: the mask as given.
    static let stand: (CIImage, CIImage) -> CIImage? = { mask, _ in mask }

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
        (bakedOnly.matted, bakedOnly.mattedSubject, bakedOnly.mattedPerson) = ([:], nil, nil)
        let fromBaked = try XCTUnwrap(EditRenderer.MaskResolver(masks: bakedOnly, guide: guide).mask(.sky))
        let resolver = EditRenderer.MaskResolver(masks: bakedOnly, guide: guide)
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
        (s[.sky].exposure, s[.person].exposure, s[.subject].saturation) = (-0.5, 0.3, 0.2)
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

    /// Opening a photo whose saved masks need matting, then its Masks tool or Auto: matted once,
    /// on open, and saved then, so the Masks tool reads them baked.
    func testOpeningMattesOnce() async throws {
        let source = try ZoomedRenderTests.fixture(width: 2400, height: 1600)
        let library = try LightsmithLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("catalog"),
                                         device: DeviceID(name: "iPhone"), now: clock.read)
        let key = "DSCF9.DNG-1"
        _ = try await library.keep(KeepRequest(key: key, name: "DSCF9", captureDate: clock.now.addingTimeInterval(-3600),
                                               original: source.url, kind: .dng, settings: EditSettings(), variantName: "Auto"))
        var measured = PhotoMeasurementsTests.masks(source)
        let person = try XCTUnwrap(measured.people?.person)
        measured.subject = SubjectMask(subject: person, coverage: 0.25, subjectTones: RegionTones(midtone: 0.5),
                                       backgroundTones: RegionTones(midtone: 0.5))
        let (old, files) = try XCTUnwrap(PhotoMeasurements.make(measured, of: source, device: "a"))
        _ = await library.recordMeasurements(old, files: files, of: key)

        let reading = PhotoReading(reference: source)
        let used = await library.useSavedMasks(of: key, in: reading)
        XCTAssertTrue(used)
        let opened = await library.item(key)?.measurements
        XCTAssertEqual(opened?.baked, true, "saved on open")
        let masks = try await library.editorMasks(of: key, reading: reading, saving: true)
        XCTAssertNotNil(masks.mattedSubject)
        XCTAssertFalse(masks.needsBaking, "read baked: nothing to matte again")
        let ref = await library.item(key)?.measurements
        XCTAssertEqual(ref, opened, "not saved again")
    }

    /// A record from before M4: an export bakes its masks over the reference decode and saves the
    /// record again, the same generation, baked; every device prefers the baked one.
    func testOlderRecordsAreBakedAndSaved() async throws {
        let source = try ZoomedRenderTests.fixture(width: 2400, height: 1600)
        let library = try LightsmithLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("catalog"),
                                         device: DeviceID(name: "iPhone"), now: clock.read)
        let key = "DSCF9.DNG-1"
        _ = try await library.keep(KeepRequest(key: key, name: "DSCF9", captureDate: clock.now.addingTimeInterval(-3600),
                                               original: source.url, kind: .dng, settings: EditSettings(), variantName: "Auto"))
        let (old, files) = try XCTUnwrap(PhotoMeasurements.make(PhotoMeasurementsTests.masks(source), of: source, device: "a"))
        XCTAssertFalse(old.baked)
        let oldRef = await library.recordMeasurements(old, files: files, of: key)
        XCTAssertEqual(oldRef?.baked, false)

        // Opening it in an editor on a read-only edit: the reading gets them baked (not saved).
        let reading = PhotoReading(reference: source)
        let used = await library.useSavedMasks(of: key, in: reading, saving: false)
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

    /// Regenerating every scene group of a record whose scene isn't baked leaves it baked;
    /// regenerating People or the Subject leaves the people's matte to be made again.
    func testRegeneratingTheSceneBakesTheRecord() throws {
        let (source, _, baked) = try fixture()
        var unbakedScene = baked
        (unbakedScene.baked, unbakedScene.matted) = ([:], [:])
        let (old, _) = try XCTUnwrap(PhotoMeasurements.make(unbakedScene, of: source, device: "a"))
        let (fresh, _) = try XCTUnwrap(PhotoMeasurements.make(baked, of: source, generation: 2, device: "a"))
        XCTAssertFalse(old.baked)
        XCTAssertTrue(old.regenerating(["scene.sky"], from: fresh).baked)
        XCTAssertFalse(old.regenerating(["scene.sky", "people"], from: fresh).baked)
        XCTAssertFalse(old.regenerating(["scene.sky", "subject"], from: fresh).baked)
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
            let person = Self.floats(EditRenderer.heldEnlarged(restored.mattedPerson!, guide: guide), e)
            let worst = zip(zip(a, b), person).map { abs($0.0 - $0.1 * (1 - $1)) }.max() ?? 1
            XCTAssertLessThan(worst, 0.002, "at \(Int(e.width)) px")
        }
    }

    /// The Subject is matted at half size too (here by the stand-in), saved, and the Subject and
    /// Background render from its matte, enlarged plainly; without the half-size decode it isn't.
    func testTheSubjectIsMattedAtHalfSize() throws {
        let (source, decoded, baked) = try fixture(width: 3600, height: 2400)
        let matted = try XCTUnwrap(baked.mattedSubject)
        XCTAssertEqual(matted.extent.size, CGSize(width: 1800, height: 1200))
        let plain = PhotoMeasurementsTests.masks(source).baking(reference: decoded, half: { nil }, matte: Self.stand)
        XCTAssertNil(plain.mattedSubject)
        XCTAssertTrue(plain.needsBaking)
        var failed = PhotoMeasurementsTests.masks(source).baking(reference: decoded, half: { try? ReferenceDecode.mattingDecode(source) },
                                                                  matte: { _, _ in nil })
        XCTAssertNil(failed.mattedSubject, "matting failed")
        XCTAssertTrue(failed.needsBaking, "tried again at the next bake")
        failed = failed.baking(reference: decoded, half: { try? ReferenceDecode.mattingDecode(source) }, matte: Self.stand)
        XCTAssertNotNil(failed.mattedSubject)

        let (record, files) = try XCTUnwrap(PhotoMeasurements.make(baked, of: source, device: "a"))
        XCTAssertTrue(record.isBaked)
        XCTAssertNotNil(record.masks["matted.subject"])
        XCTAssertEqual(EditMasks.Snapshot.group(ofKind: "matted.subject"), "subject", "regenerated with the Subject")
        let restored = try XCTUnwrap(record.masks(files: { files[$0] }))
        XCTAssertEqual(restored.mattedSubject.flatMap { MaskPlane($0, depth: .uint8) }, MaskPlane(matted, depth: .uint8))
        XCTAssertFalse(restored.needsBaking)

        let guide = EditRenderer.maskGuide(try EditRenderer.decode(source, settings: EditSettings())), e = guide.extent
        let resolver = EditRenderer.MaskResolver(masks: restored, guide: guide)
        let subject = try XCTUnwrap(resolver.mask(.subject)), background = try XCTUnwrap(resolver.mask(.background))
        let enlarged = Self.floats(EditRenderer.heldEnlarged(restored.mattedSubject!, guide: guide), e)
        XCTAssertLessThan(zip(Self.floats(subject, e), enlarged).map { abs($0 - $1) }.max() ?? 1, 0.002)
        XCTAssertLessThan(zip(Self.floats(background, e), enlarged).map { abs($0 - (1 - $1)) }.max() ?? 1, 0.002)

        // The people too (here no Subject among them: as they are), saved, and laid plainly.
        let person = try XCTUnwrap(restored.mattedPerson)
        XCTAssertEqual(person.extent.size, CGSize(width: 1800, height: 1200))
        XCTAssertNotNil(record.masks["matted.person"])
        let laid = Self.floats(EditRenderer.heldEnlarged(person, guide: guide), e)
        XCTAssertLessThan(zip(Self.floats(try XCTUnwrap(resolver.mask(.person)), e), laid).map { abs($0 - $1) }.max() ?? 1, 0.002)
        // Regenerating People or the Subject drops it, to be made again from the current ones.
        XCTAssertNil(record.regenerating(["people"], from: record).masks["matted.person"])
        XCTAssertNil(record.regenerating(["subject"], from: record).masks["matted.person"])
        XCTAssertFalse(record.regenerating(["people"], from: record).baked)
        XCTAssertNotNil(record.regenerating(["scene.sky"], from: record).masks["matted.person"])
    }

    /// A record baked by M4b1 (bake 2) keeps its baked and matted files and only has the Subject
    /// and the people matted: read, it isn't baked; baked, the same files plus theirs.
    func testABakeTwoRecordOnlyMattesTheSubject() throws {
        let (source, decoded, baked) = try fixture()
        var two = baked
        (two.mattedSubject, two.mattedPerson) = (nil, nil)
        var (old, files) = try XCTUnwrap(PhotoMeasurements.make(two, of: source, device: "a"))
        (old.baked, old.bakeVersion) = (true, 2)
        let read = try LibraryCoding.decoder().decode(PhotoMeasurements.self, from: LibraryCoding.encoder().encode(old))
        XCTAssertEqual(read.masks, old.masks, "nothing left out")
        XCTAssertFalse(read.isBaked)
        let masks = try XCTUnwrap(read.masks(files: { files[$0] }))
        XCTAssertTrue(masks.needsBaking)
        XCTAssertFalse(masks.needsFitting)
        let again = masks.baking(reference: decoded, half: { try? ReferenceDecode.mattingDecode(source) }, matte: Self.stand)
        let (upgraded, _) = try XCTUnwrap(read.baking(again))
        XCTAssertTrue(upgraded.isBaked)
        XCTAssertEqual(upgraded.masks.filter { $0.key != "matted.subject" && $0.key != "matted.person" }, old.masks)
        XCTAssertNotNil(upgraded.masks["matted.subject"])
        XCTAssertNotNil(upgraded.masks["matted.person"])
    }

    /// An app from before M4b2 regenerating the Subject of a current record drops the Subject's
    /// matte and keeps the people's (made from it), still marked baked: read, the people's matte
    /// is dropped too and the record isn't baked, so both are made again.
    func testAnOlderAppsRegenerateIsMattedAgain() throws {
        let (source, _, baked) = try fixture()
        var (record, _) = try XCTUnwrap(PhotoMeasurements.make(baked, of: source, device: "a"))
        XCTAssertTrue(record.isBaked)
        record.masks["matted.subject"] = nil
        let read = try LibraryCoding.decoder().decode(PhotoMeasurements.self, from: LibraryCoding.encoder().encode(record))
        XCTAssertFalse(read.isBaked)
        XCTAssertNil(read.masks["matted.person"])
    }

    /// An edit kept from before a Subject Regenerate renders the people as measured, not with
    /// the people's matte made from the current Subject.
    func testAnEarlierSubjectLeavesThePeopleUnmatted() throws {
        let (source, _, baked) = try fixture()
        let (record, files) = try XCTUnwrap(PhotoMeasurements.make(baked, of: source, device: "a"))
        var next = record.regenerating(["subject"], from: record)
        next.masks["matted.person"] = record.masks["matted.person"]  // matted again from the new Subject
        XCTAssertNotNil(try XCTUnwrap(next.masks(files: { files[$0] })).mattedPerson)
        let before = try XCTUnwrap(next.masks(for: ["subject": 1], files: { files[$0] }))
        XCTAssertNil(before.mattedPerson)
        XCTAssertNotNil(before.mattedSubject)
    }

    /// A bake-3 record (the Subject matted, the people not yet) mattes only the people, from the
    /// Subject's matte it has.
    func testABakeThreeRecordOnlyMattesThePeople() throws {
        let (source, decoded, baked) = try fixture()
        var three = baked
        three.mattedPerson = nil
        XCTAssertTrue(three.needsBaking)
        var matted = 0
        let again = three.baking(reference: decoded, half: { try? ReferenceDecode.mattingDecode(source) },
                                 matte: { matted += 1; return Self.stand($0, $1) })
        XCTAssertEqual(matted, 0, "the Subject's matte kept")
        XCTAssertNotNil(again.mattedPerson)
        XCTAssertFalse(again.needsBaking)
    }

    /// When matting fails, the record keeps what was made (the scene's baked and matted masks),
    /// not baked; the next bake mattes only the Subject and the people, and the record is baked.
    func testWhatWasMadeIsKeptWhenMattingFails() throws {
        let (source, decoded, baked) = try fixture()
        var plain = baked
        (plain.baked, plain.matted, plain.mattedSubject, plain.mattedPerson) = ([:], [:], nil, nil)
        let (record, files) = try XCTUnwrap(PhotoMeasurements.make(plain, of: source, device: "a"))
        let read = try XCTUnwrap(record.masks(files: { files[$0] }))
        let half = { try? ReferenceDecode.mattingDecode(source) }
        let failed = read.baking(reference: decoded, half: half, matte: { _, _ in nil })
        XCTAssertTrue(failed.needsSubjectMatte && failed.needsPersonMatte && !failed.needsFitting && failed.unmatted.isEmpty)
        let (partial, more) = try XCTUnwrap(record.baking(failed))
        XCTAssertFalse(partial.isBaked)
        XCTAssertNotNil(partial.masks["matted.scene.sky"])
        XCTAssertNil(partial.masks["matted.subject"])
        let all = files.merging(more) { $1 }
        let again = try XCTUnwrap(partial.masks(files: { all[$0] }))
        XCTAssertFalse(again.needsFitting)
        XCTAssertTrue(again.unmatted.isEmpty, "the sky's matte kept")
        let (done, _) = try XCTUnwrap(partial.baking(again.baking(reference: decoded, half: half, matte: Self.stand)))
        XCTAssertTrue(done.isBaked)
        XCTAssertNil(done.baking(again.baking(reference: decoded, half: half, matte: Self.stand)), "nothing new: not saved again")
    }

    /// A scene region's held map (the people taken out) is keyed on the person mask taken out:
    /// a new matted Person makes it again.
    func testASceneRegionsHeldMapFollowsTheMattedPerson() throws {
        let (_, decoded, baked) = try fixture()
        let guide = EditRenderer.maskGuide(decoded), e = guide.extent
        let maps = HeldMaps(rect: e)
        func sky(_ masks: EditMasks) -> [Float] {
            Self.floats(EditRenderer.$heldMaps.withValue(maps) { EditRenderer.MaskResolver(masks: masks, guide: guide).mask(.sky)! }, e)
        }
        _ = sky(baked)
        var other = baked
        let person = try XCTUnwrap(baked.mattedPerson)
        other.mattedPerson = CIImage(color: .white).cropped(to: person.extent)
        XCTAssertNotEqual(sky(other), Self.floats(EditRenderer.MaskResolver(masks: baked, guide: guide).mask(.sky)!, e))
        XCTAssertEqual(sky(other), Self.floats(EditRenderer.MaskResolver(masks: other, guide: guide).mask(.sky)!, e))
    }

    /// A layer with steps on a matted mask (half size) held with a render's maps is the same as
    /// made afresh, at the reference size and over the full-size picture; a new Choke replaces
    /// the held map rather than adding one.
    func testStepsOnAMattedMaskHoldAlike() throws {
        let (source, decoded, baked) = try fixture(width: 3600, height: 2400)
        var layer = Mask(.sky)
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
            var second = Mask(id: UUID(), mask: AutoMaskRef(.sky))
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
        let library = try LightsmithLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("catalog"),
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
    /// from the saved files (a second device) to the same pixels. RAF from LIGHTSMITH_TEST_RAF.
    func testARealPhotosMasksAreBakedAndRenderAsSaved() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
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
        for group in found { if let region = MaskRegion.allCases.first(where: { $0.sceneGroup == group }) { s[region].saturation = 0.2 } }
        let analysis = try reading.analysis
        func render(_ m: EditMasks) -> [UInt8] {
            RenderCostProbeTests.draw(EditRenderer.finish(decoded, settings: s, analysis: analysis, masks: m, noise: source.frameNoise),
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
