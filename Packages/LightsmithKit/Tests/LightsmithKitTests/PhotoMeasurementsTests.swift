@testable import LightsmithKit
import CoreImage
import XCTest

/// Auto masks saved with the photo (docs/MASKS-PLAN.md M2): mask files come back exactly,
/// every device keeps the same measurements, and saved ones are used whatever the models,
/// system or reference decode now.
final class PhotoMeasurementsTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoMeasurementsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: Files

    /// Hand-made masks over `source`'s reference size: people (a soft left half, a skin blob),
    /// an empty subject, a scene map at its grid.
    static func masks(_ source: EditRenderer.Source) -> EditMasks {
        let scale = source.scale(forLongEdge: EditAnalysis.decodeLongEdge)
        let (w, h) = (Int((source.size.width * scale).rounded()), Int((source.size.height * scale).rounded()))
        let person = EditRenderer.maskImage((0..<w * h).map { i in Float(max(0, 1 - Double(i % w) / Double(w / 2))) }, width: w, height: h)
        let skin = EditRenderer.maskImage((0..<w * h).map { i in
            let (x, y) = (i % w, i / w)
            return hypot(Double(x - w / 4), Double(y - h / 2)) < Double(h) / 8 ? 0.8 : 0
        }, width: w, height: h)
        let empty = EditRenderer.maskImage([Float](repeating: 0, count: w * h), width: w, height: h)
        let grid = EditRenderer.lumaImage((0..<96 * 64).map { Float($0 / 96) / 63 }, width: 96, height: 64)
        var masks = EditMasks(people: PeopleMask(person: person, skin: skin, personCoverage: 0.25, skinCoverage: 0.02,
                                                 personTones: RegionTones(midtone: 0.4)),
                              scene: SceneMask(maps: [.sky: grid], coverage: [.sky: 0.5], confident: [.sky: 0.9],
                                               tones: [.sky: RegionTones(midtone: 0.6)], inferenceSeconds: 0.1),
                              sceneError: nil)
        masks.subject = SubjectMask(subject: empty, coverage: 0, subjectTones: RegionTones(midtone: 0.5),
                                    backgroundTones: RegionTones(midtone: 0.5))
        masks.classes = [.sun: 0.7]
        return masks
    }

    /// Saved and read back, the masks are the same pixels and values as measured (8-bit); an
    /// empty mask needs no file; the record survives JSON as the library writes it.
    func testMaskFilesComeBackExactly() throws {
        let source = try ZoomedRenderTests.fixture()
        let masks = Self.masks(source)
        let (measurements, files) = try XCTUnwrap(PhotoMeasurements.make(masks, of: source, device: "a"))
        XCTAssertEqual(Set(files.keys), measurements.files())
        XCTAssertTrue(try XCTUnwrap(measurements.masks["subject"]).isEmpty, "an empty mask")
        XCTAssertEqual(files.count, 3, "person, skin, sky")
        XCTAssertTrue(measurements.measured.planes.isEmpty, "planes are files")
        let coded = try LibraryCoding.decoder().decode(PhotoMeasurements.self, from: LibraryCoding.encoder().encode(measurements))
        XCTAssertEqual(coded, measurements)

        let restored = try XCTUnwrap(coded.masks(files: { files[$0] }))
        let a = try XCTUnwrap(masks.snapshot(of: source)), b = try XCTUnwrap(restored.snapshot(of: source))
        XCTAssertEqual(a, b, "the same planes, byte for byte, and the same values")
        XCTAssertEqual(restored.people?.person.extent, masks.people?.person.extent, "placed back in the whole frame")

        // The same pixels measured again (another device) name the same files.
        let (again, _) = try XCTUnwrap(PhotoMeasurements.make(restored, of: source, device: "b"))
        XCTAssertEqual(again.masks, measurements.masks)
        // A file missing: nothing rather than a mask short.
        let first = try XCTUnwrap(files.keys.first)
        XCTAssertNil(coded.masks(files: { $0 == first ? nil : files[$0] }))
    }

    /// The regions found, from the record alone (no mask file read): the same as the masks,
    /// with nothing measured, with a scene group under its threshold, and mountains without sky.
    func testRegionsFromTheRecordMatchTheMasks() throws {
        let source = try ZoomedRenderTests.fixture()
        let full = Self.masks(source)
        let grid = try XCTUnwrap(full.scene?.maps[.sky])
        func check(_ masks: EditMasks, _ label: String) throws {
            let (measurements, _) = try XCTUnwrap(PhotoMeasurements.make(masks, of: source, device: "a"))
            XCTAssertEqual(measurements.regions, masks.regions, label)
        }
        XCTAssertTrue(full.regions.isSuperset(of: [.person, .skin, .subject, .background, .sky]))
        try check(full, "people, subject and sky")
        let scene = SceneMask(maps: [.sky: grid, .mountain: grid, .water: grid],
                              coverage: [.sky: 0.0001, .mountain: 0.3, .water: 0.3],
                              confident: [.sky: 0.9, .mountain: 0.9, .water: 0.9], tones: [:], inferenceSeconds: 0.1)
        let landscape = EditMasks(people: nil, scene: scene, sceneError: nil)
        XCTAssertEqual(landscape.regions, [.water], "no mountains without sky; no people or subject")
        try check(landscape, "sky too small, so no mountains; water")
        try check(EditMasks(people: nil, scene: nil, sceneError: nil), "nothing found")
    }

    /// The crop keeps a margin and the PNG is much smaller than the frame.
    func testFilesAreCropped() throws {
        let source = try ZoomedRenderTests.fixture()
        let (measurements, files) = try XCTUnwrap(PhotoMeasurements.make(Self.masks(source), of: source, device: "a"))
        let skin = try XCTUnwrap(measurements.masks["skin"])
        XCTAssertLessThan(skin.boxWidth * skin.boxHeight, skin.width * skin.height / 4)
        XCTAssertGreaterThan(skin.left, 0)
        XCTAssertLessThan(try XCTUnwrap(files[skin.fileName]).count, skin.width * skin.height / 20)
    }

    /// Two devices' measurements: Regenerate's later generation, else the first measured.
    func testEveryDeviceKeepsTheSameMeasurements() throws {
        let source = try ZoomedRenderTests.fixture()
        let masks = Self.masks(source)
        func ref(_ device: String, at seconds: Double, generation: Int = 1) throws -> PhotoMeasurements.Ref {
            let made = try XCTUnwrap(PhotoMeasurements.make(masks, of: source, generation: generation, device: device,
                                                            made: Date(timeIntervalSince1970: seconds))).0
            return try XCTUnwrap(made.stored()).ref
        }
        let early = try ref("b", at: 10), late = try ref("a", at: 20), regenerated = try ref("a", at: 30, generation: 2)
        XCTAssertNotEqual(early.file, late.file, "named by content")
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(early, late), early)
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(late, early), early)
        XCTAssertEqual(PhotoMeasurements.Ref.preferred(early, regenerated), regenerated)

        // Through the item merge, whichever copy wins on its stamp.
        let base = LibraryPhotoItem(key: "k", name: "DSCF1", captureDate: nil, moment: nil,
                              original: Original(fileName: "DSCF1.RAF", kind: .raf, size: 1), mainVariant: UUID(),
                              modified: Stamp(date: Date(timeIntervalSince1970: 5), device: DeviceID(name: "x")))
        var a = base, b = base
        a.measurements = late
        b.measurements = early
        XCTAssertEqual(a.filled(from: [b]).measurements, early)
        XCTAssertEqual(b.filled(from: [a]).measurements, early)
        var none = base
        none.measurements = nil
        XCTAssertEqual(none.filled(from: [a]).measurements, late)
    }

    /// A real photo's masks (people, faces, subject, scene) saved and read back: the same
    /// planes and values, and the same render. RAF from LIGHTSMITH_TEST_RAF.
    func testARealPhotosMasksComeBackExactly() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
        let source = try EditRenderer.Source(url: url)
        let reading = PhotoReading(reference: source)
        let masks = try reading.masks
        let (measurements, files) = try XCTUnwrap(PhotoMeasurements.make(masks, of: source, device: "a"))
        let restored = try XCTUnwrap(measurements.masks(files: { files[$0] }))
        XCTAssertEqual(try XCTUnwrap(restored.snapshot(of: source)), try XCTUnwrap(masks.snapshot(of: source)))
        XCTAssertEqual(restored.faces?.faces.count, masks.faces?.faces.count)

        // Rendered with the masks as saved, twice over: the same pixels.
        var s = EditSettings.unedited(source)
        (s[.person].exposure, s[.sky].exposure, s[.subject].exposure, s.faceEyes, s.faceSkin) = (0.5, -0.5, 0.3, 0.6, 0.5)
        let (again, againFiles) = try XCTUnwrap(PhotoMeasurements.make(restored, of: source, device: "b"))
        let twice = try XCTUnwrap(again.masks(files: { againFiles[$0] }))
        let decoded = try reading.decoded, analysis = try reading.analysis
        func render(_ m: EditMasks) -> [UInt8] {
            RenderCostProbeTests.draw(EditRenderer.finish(decoded, settings: s, analysis: analysis, masks: m, noise: source.frameNoise),
                                      decoded.extent.integral)
        }
        XCTAssertEqual(render(restored), render(twice))
        let bytes = files.values.reduce(0) { $0 + $1.count }
        let record = try XCTUnwrap(measurements.stored())
        let item = try LibraryCoding.encoder().encode(record.ref)
        print(String(format: "SAVED MASKS %@: %d masks, %d mask files, %d KB; record file %d KB; in the item %d bytes",
                     url.lastPathComponent, measurements.masks.count, files.count, bytes / 1024, record.data.count / 1024, item.count))
    }

    // MARK: Library

    /// Measured on one device, the other renders the very same masks from the store without
    /// measuring; its own measuring later doesn't replace them; Regenerate on it does, for both.
    func testASecondDeviceUsesTheSavedMasks() async throws {
        try requireBundledModels()
        let source = try ZoomedRenderTests.fixture()
        let phone = try library("iPhone"), mac = try library("Mac")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let measured = Self.masks(source)

        let saved = await phone.saveMeasured(measured, source: source, of: request.key)
        let expected = try XCTUnwrap(saved.snapshot(of: source))
        XCTAssertEqual(expected, try XCTUnwrap(measured.snapshot(of: source)))
        try await sent(phone)

        try await mac.reconcile()
        let macSaved = await mac.savedMasks(of: request.key)
        let onMac = try XCTUnwrap(macSaved)
        XCTAssertEqual(try XCTUnwrap(onMac.masks.snapshot(of: source)), expected)

        // An export on the Mac: the saved masks, no measuring (the original isn't even a RAW).
        let found = await mac.variant(item.mainVariant, of: request.key)
        var variant = try XCTUnwrap(found)
        variant.settings[.person].exposure = 0.5
        XCTAssertTrue(variant.settings.needsMasks)
        let forExport = await mac.masks(for: variant, of: request.key, original: request.original)
        XCTAssertEqual(try XCTUnwrap(forExport?.snapshot(of: source)), expected)

        // The Mac measuring again (other pixels) keeps the phone's.
        var other = Self.masks(source)
        other.classes = [.indoor: 1]
        let kept = await mac.saveMeasured(other, source: source, of: request.key)
        XCTAssertEqual(kept.classes, measured.classes)

        // An editor's reading gets them instead of measuring.
        let reading = PhotoReading(reference: source)
        let used = await mac.useSavedMasks(of: request.key, in: reading)
        XCTAssertTrue(used)
        // Baked as they're given (M4; the depth too), the saved masks otherwise.
        var given = try reading.masks
        XCTAssertFalse(given.needsBaking)
        (given.baked, given.matted, given.mattedSubject, given.mattedPerson, given.depth) = ([:], [:], nil, nil, nil)
        XCTAssertEqual(try XCTUnwrap(given.snapshot(of: source)), expected)
        // Priming then doesn't run the people or scene models (only the masks need them).
        reading.prime([.people, .scene])
        XCTAssertFalse(reading.timings.contains("people") || reading.timings.contains("scene"), reading.timings)

        // Regenerate on the Mac: a later generation, which the phone takes.
        let (next, files) = try XCTUnwrap(PhotoMeasurements.make(other, of: source, generation: 2, device: "mac"))
        await mac.recordMeasurements(next, files: files, of: request.key, regenerated: true)
        try await sent(mac)
        try await phone.reconcile()
        let phoneSaved = await phone.savedMasks(of: request.key)
        let onPhone = try XCTUnwrap(phoneSaved)
        XCTAssertEqual(onPhone.measurements.generation, 2)
        XCTAssertEqual(onPhone.masks.classes, other.classes)
    }

    /// A measurement file that doesn't upload holds back the item that refers to it, so no
    /// device sees measurements whose files aren't in the store; it goes once they're there.
    func testTheItemWaitsForItsMeasurementFiles() async throws {
        let source = try ZoomedRenderTests.fixture()
        let gate = GatedStore(store.device())
        let phone = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("iPhone-catalog"),
                                       device: DeviceID(name: "iPhone"), now: clock.read)
        let mac = try library("Mac")
        let request = try keepRequest(1)
        _ = try await phone.keep(request)
        await gate.setFailMeasurementFiles(true)
        _ = await phone.saveMeasured(Self.masks(source), source: source, of: request.key)
        let local = await phone.savedMasks(of: request.key, fetching: false)
        XCTAssertNotNil(local, "used here at once, from this device's copies")
        _ = await phone.flushOutbox()
        try await mac.reconcile()
        let early = await mac.item(request.key)
        XCTAssertNil(early?.measurements, "no reference before its files")

        await gate.setFailMeasurementFiles(false)
        try await sent(phone)
        try await mac.reconcile()
        let onMac = await mac.savedMasks(of: request.key)
        XCTAssertNotNil(onMac)
    }

    /// A brush painted on one device (docs/MASKS-PLAN.md M5 step 3): its file goes to the store
    /// ahead of the variant that refers to it, which waits while it doesn't upload; the other
    /// device fetches it for the variant's renders.
    func testBrushFilesGoAheadOfTheVariant() async throws {
        let gate = GatedStore(store.device())
        let phone = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("iPhone-catalog"),
                                       device: DeviceID(name: "iPhone"), now: clock.read)
        let mac = try library("Mac")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await sent(phone)
        try await mac.reconcile()
        // Painted into its own `DrawnMasks`, so the app's shared one, which both libraries here
        // read, hasn't got it.
        let canvas = try XCTUnwrap(BrushCanvas(brush: MaskBrush(), decodedSize: CGSize(width: 300, height: 200)))
        canvas.begin(size: 0.1, feather: 0.5, erase: false)
        canvas.paint(to: CGPoint(x: 0.4, y: 0.5))
        let (brush, png) = try XCTUnwrap(canvas.finish(drawn: DrawnMasks()))
        let file = try XCTUnwrap(brush.file)
        var settings = EditSettings()
        let id = settings.addMaskItem(.brush)
        settings[brush: id, selection: id] = brush
        settings[layer: id].exposure = 0.5

        await gate.setFailMeasurementFiles(true)
        await phone.saveDrawn(file, png: try XCTUnwrap(png), of: request.key)
        _ = try await phone.updateVariant(item.mainVariant, of: request.key, settings: settings)
        _ = await phone.flushOutbox()
        try await mac.reconcile()
        let early = await mac.variant(item.mainVariant, of: request.key)
        XCTAssertNotEqual(early?.settings, settings, "not before its brush's file")

        await gate.setFailMeasurementFiles(false)
        try await sent(phone)
        try await mac.reconcile()
        let synced = await mac.variant(item.mainVariant, of: request.key)
        let variant = try XCTUnwrap(synced)
        XCTAssertEqual(variant.settings, settings)
        XCTAssertFalse(mac.hasDrawn(variant))
        XCTAssertFalse(variant.settings.needsMasks, "nothing measured")
        _ = await mac.masks(for: variant, of: request.key, original: request.original)
        XCTAssertTrue(mac.hasDrawn(variant), "fetched for its renders")
        XCTAssertEqual(DrawnMasks.shared.plane(file), canvas.plane)
    }

    /// Regenerate: previews of the variants that use masks are due again, under a new version,
    /// so a preview made with the old masks is never fetched for the new ones; here and on the
    /// device that syncs it.
    func testRegenerateMakesMaskPreviewsAgain() async throws {
        let source = try ZoomedRenderTests.fixture()
        let phone = try library("iPhone"), mac = try library("Mac")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        var s = EditSettings.unedited(source)
        s[.person].exposure = 0.5
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: s)
        _ = await phone.saveMeasured(Self.masks(source), source: source, of: request.key)
        try await sent(phone)
        try await mac.reconcile()
        let ref = VariantRef(key: request.key, id: item.mainVariant)
        for library in [phone, mac] {
            try await library.storePreview(previewBytes("old masks"), for: ref, share: false)
        }
        let found = await phone.variant(item.mainVariant, of: request.key)
        let variant = try XCTUnwrap(found)
        let before = await phone.previewVersion(variant, of: request.key)

        var other = Self.masks(source)
        other.classes = [.indoor: 1]
        let (next, files) = try XCTUnwrap(PhotoMeasurements.make(other, of: source, generation: 2, device: "phone"))
        await phone.recordMeasurements(next, files: files, of: request.key, regenerated: true)
        let after = await phone.previewVersion(variant, of: request.key)
        XCTAssertNotEqual(after, before)
        let due = await phone.previewsDue
        XCTAssertTrue(due.contains(ref))
        try await sent(phone)
        try await mac.reconcile()
        let dueOnMac = await mac.previewsDue
        XCTAssertTrue(dueOnMac.contains(ref), "the other device makes it again too")
    }

    /// The first masks saved change what a masked variant's preview is shared under: its preview
    /// is made again, here and on the other device, so devices without the original find one.
    func testFirstMasksMakeMaskPreviewsAgain() async throws {
        let source = try ZoomedRenderTests.fixture()
        let phone = try library("iPhone"), mac = try library("Mac")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        var s = EditSettings.unedited(source)
        s[.person].exposure = 0.5
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: s)
        try await sent(phone)
        try await mac.reconcile()
        let ref = VariantRef(key: request.key, id: item.mainVariant)
        for library in [phone, mac] {
            try await library.storePreview(previewBytes("measured masks"), for: ref, share: false)
        }
        _ = await phone.saveMeasured(Self.masks(source), source: source, of: request.key)
        let due = await phone.previewsDue
        XCTAssertTrue(due.contains(ref))
        try await sent(phone)
        try await mac.reconcile()
        let dueOnMac = await mac.previewsDue
        XCTAssertTrue(dueOnMac.contains(ref), "the other device makes it again too")
    }

    /// A photo's first masks, measured for its preview, save its record (a new preview
    /// version): the preview made with them is kept, not thrown away and made again.
    func testThePreviewMadeWithTheFirstMasksIsKept() async throws {
        let source = try ZoomedRenderTests.fixture()
        let phone = try library("iPhone")
        var request = try keepRequest(1)
        var s = EditSettings.unedited(source)
        s[.person].exposure = 0.5
        request = KeepRequest(key: request.key, name: request.name, captureDate: request.captureDate,
                              original: source.url, kind: .raf, settings: s, variantName: "Auto")
        let item = try await phone.keep(request)
        let ref = VariantRef(key: request.key, id: item.mainVariant)
        let due = await phone.previewsDue
        XCTAssertTrue(due.contains(ref))
        await phone.renderDuePreviews(with: StubRenderer())
        let measured = await phone.item(request.key)
        XCTAssertNotNil(measured?.measurements, "measured and saved for the preview")
        let still = await phone.previewsDue
        XCTAssertFalse(still.contains(ref), "the preview was kept")
    }

    /// A photo whose saved masks can't be read here (offline): background renders wait for them
    /// rather than measuring their own, and Regenerate of one mask doesn't save a record of it
    /// alone over the others.
    func testSavedMasksThatCantBeReadAreWaitedFor() async throws {
        try requireBundledModels()
        let source = try ZoomedRenderTests.fixture()
        let phone = try library("iPhone")
        let gate = GatedStore(store.device())
        let mac = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("Mac-catalog"),
                                     device: DeviceID(name: "Mac"), now: clock.read)
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        var s = EditSettings.unedited(source)
        s[.person].exposure = 0.5
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: s)
        _ = await phone.saveMeasured(Self.masks(source), source: source, of: request.key)
        try await sent(phone)
        await gate.setFailMeasurementReads(true)
        try await mac.reconcile()
        let found = await mac.variant(item.mainVariant, of: request.key)
        let variant = try XCTUnwrap(found)
        let onPhone = await phone.savedMeasurements(of: request.key)
        let groups = try XCTUnwrap(onPhone).groups

        let background = await mac.masks(for: variant, of: request.key, original: source.url, background: true)
        XCTAssertNil(background, "waits for the saved masks")
        do {
            _ = try await mac.regenerateMasks(of: request.key, groups: ["scene.sky"], source: source)
            XCTFail("regenerated over a record it couldn't read")
        } catch is LightsmithLibrary.SavedMasksUnreadable {}

        await gate.setFailMeasurementReads(false)
        let saved = await mac.savedMeasurements(of: request.key)
        XCTAssertEqual(saved?.groups, groups, "the record is as it was")
    }

    // MARK: Per-mask versions (M3)

    /// The masks again with a different sky (the grid turned over) and people's coverage.
    static func otherMasks(_ source: EditRenderer.Source) -> EditMasks {
        var m = masks(source)
        let grid = EditRenderer.lumaImage((0..<96 * 64).map { 1 - Float($0 / 96) / 63 }, width: 96, height: 64)
        m = EditMasks(people: m.people.map { PeopleMask(person: $0.person, skin: $0.skin, personCoverage: 0.5, skinCoverage: 0.1,
                                                         personTones: RegionTones(midtone: 0.3)) },
                      scene: SceneMask(maps: [.sky: grid], coverage: [.sky: 0.45], confident: [.sky: 0.8],
                                       tones: [.sky: RegionTones(midtone: 0.7)], inferenceSeconds: 0.1),
                      sceneError: nil)
        return m
    }

    /// Regenerate of one mask: only that group changes and moves a version on; its version
    /// before is kept, and an edit naming it renders it.
    func testRegeneratingOneMaskKeepsTheOneBefore() throws {
        let source = try ZoomedRenderTests.fixture()
        let (first, firstFiles) = try XCTUnwrap(PhotoMeasurements.make(Self.masks(source), of: source, device: "a"))
        let (fresh, freshFiles) = try XCTUnwrap(PhotoMeasurements.make(Self.otherMasks(source), of: source, generation: 2, device: "a"))
        XCTAssertEqual(first.groups, ["people", "subject", "scene.sky"])
        let next = first.regenerating(["scene.sky"], from: fresh)
        XCTAssertEqual(next.generation, 2)
        XCTAssertEqual(next.version(of: "scene.sky"), 2)
        XCTAssertEqual(next.version(of: "people"), 1)
        XCTAssertEqual(next.masks["scene.sky"], fresh.masks["scene.sky"])
        XCTAssertEqual(next.masks["person"], first.masks["person"], "people untouched")
        XCTAssertEqual(next.measured.people, first.measured.people)
        XCTAssertEqual(next.measured.scene?.coverage["sky"], 0.45)
        XCTAssertEqual(next.earlier["scene.sky"]?.version, 1)
        let coded = try LibraryCoding.decoder().decode(PhotoMeasurements.self, from: LibraryCoding.encoder().encode(next))
        XCTAssertEqual(coded, next)

        let all = firstFiles.merging(freshFiles) { a, _ in a }
        func sky(_ m: EditMasks) -> [Float] {
            EditRenderer.rgbaFloats(m.scene!.maps[.sky]!, bounds: CGRect(x: 0, y: 0, width: 96, height: 64), colorSpace: nil)
        }
        let now = try XCTUnwrap(next.masks(files: { all[$0] }))
        let undone = try XCTUnwrap(next.masks(for: ["scene.sky": 1], files: { all[$0] }))
        XCTAssertEqual(sky(now), sky(try XCTUnwrap(fresh.masks(files: { all[$0] }))))
        XCTAssertEqual(sky(undone), sky(try XCTUnwrap(first.masks(files: { all[$0] }))), "the edit's version before")
        XCTAssertEqual(undone.coverage(.sky), 0.5)
        XCTAssertEqual(next.masks(for: ["scene.sky": 7], files: { all[$0] }).map(sky), sky(now), "a version not kept: the current")
        XCTAssertTrue(next.files(for: ["scene.sky": 1]).isSuperset(of: next.files()))
        XCTAssertEqual(next.allFiles, next.files(for: ["scene.sky": 1]))
        // Again: the version before is now 2; 1 is gone.
        let third = next.regenerating(["scene.sky"], from: first)
        XCTAssertEqual(third.version(of: "scene.sky"), 3)
        XCTAssertEqual(third.earlier["scene.sky"]?.version, 2)
    }

    /// An edit kept from before a Regenerate names the versions it was made on; undone, it
    /// renders them; Regenerate moves every other variant that names one back to the current.
    func testRegenerateMovesOtherVariantsToTheNewMask() async throws {
        try requireBundledModels()
        let source = try ZoomedRenderTests.fixture()
        let phone = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        var s = EditSettings.unedited(source)
        s[.sky].exposure = -0.5
        _ = await phone.saveMeasured(Self.masks(source), source: source, of: request.key)
        let pinned = s.pinningMasks(["scene.sky": 1, "people": 1])
        XCTAssertEqual(pinned.maskVersions, ["scene.sky": 1], "only the layers it has")
        XCTAssertEqual(pinned.unpinningMasks(["scene.sky"]), s)
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: pinned)
        let second = try await phone.duplicateVariant(item.mainVariant, of: request.key)
        let (_, before) = try await phone.regenerateMasks(of: request.key, groups: ["scene.sky"], source: source,
                                                          editing: item.mainVariant)
        XCTAssertEqual(before, ["scene.sky": 1])
        let saved = await phone.savedMeasurements(of: request.key)
        XCTAssertEqual(saved?.version(of: "scene.sky"), 2)
        let moved = await phone.variant(second.id, of: request.key)
        XCTAssertEqual(moved?.settings.maskVersions, [:], "the other variant is on the new mask")
        let editing = await phone.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(editing?.settings.maskVersions, ["scene.sky": 1], "the one being edited is its editor's")
    }

    /// Saved masks stay whatever the models, system or reference decode are now: only
    /// Regenerate replaces them.
    func testSavedMasksOutliveModelAndSystemChanges() async throws {
        let source = try ZoomedRenderTests.fixture()
        let phone = try library("iPhone")
        let request = try keepRequest(1)
        _ = try await phone.keep(request)
        var (measurements, files) = try XCTUnwrap(PhotoMeasurements.make(Self.masks(source), of: source, device: "a"))
        measurements.measured.key.system = "Version 1.0"
        measurements.measured.key.models = ["an older model"]
        measurements.measured.referenceVersion = ReferenceDecode.version - 1
        await phone.recordMeasurements(measurements, files: files, of: request.key)
        let saved = await phone.savedMasks(of: request.key)
        XCTAssertNotNil(saved)
        XCTAssertEqual(saved?.measurements.measured.key.system, "Version 1.0")
    }

    /// Measurement files are in the folder store's photo folder, and gone with the photo.
    func testFolderStoreKeepsMaskFiles() async throws {
        let root = temp.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = FolderStore(folder: LibraryFolder(root: root), stateDirectory: nil)
        let item = LibraryPhotoItem(key: "k", name: "DSCF1", captureDate: clock.now, moment: nil,
                              original: Original(fileName: "DSCF1.RAF", kind: .raf, size: 1), mainVariant: UUID(),
                              modified: Stamp(date: clock.now, device: DeviceID(name: "x")))
        try await folder.write(LibraryCoding.encoder().encode(item), as: .item, of: item)
        try await folder.putMeasurementFile(Data("png".utf8), named: "abc.png", of: item)
        try await folder.putMeasurementFile(Data("other".utf8), named: "abc.png", of: item)
        let read = try await folder.readMeasurementFile(named: "abc.png", of: item)
        XCTAssertEqual(read, Data("png".utf8), "written once")
        let missing = try await folder.readMeasurementFile(named: "def.png", of: item)
        XCTAssertNil(missing)
        try await folder.remove(item)
        let gone = try await folder.readMeasurementFile(named: "abc.png", of: item)
        XCTAssertNil(gone)
    }

    // MARK: Helpers

    /// Waits for `library`'s outbox to empty (measurements are sent in the background).
    func sent(_ library: LightsmithLibrary) async throws {
        for _ in 0..<500 {
            if await library.flushOutbox() == 0 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the outbox didn't empty")
    }

    func library(_ name: String) throws -> LightsmithLibrary {
        try LightsmithLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("\(name)-catalog"),
                           device: DeviceID(name: name), now: clock.read)
    }

    func keepRequest(_ n: Int) throws -> KeepRequest {
        let bytes = 1000 + n
        let dir = temp.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("DSCF\(n).RAF")
        try Data(repeating: UInt8(truncatingIfNeeded: bytes), count: bytes).write(to: url)
        return KeepRequest(key: "DSCF\(n).RAF-\(bytes)", name: "DSCF\(n)", captureDate: clock.now.addingTimeInterval(-3600),
                           original: url, kind: .raf, settings: EditSettings(), variantName: "Auto")
    }
}
