import CoreImage
import simd
@testable import LightsmithKit
import XCTest

/// Refined stocks (docs/STOCK-REFINERY-PLAN.md, milestone 1): versions named by their settings,
/// the stock's settings and the photo's in one pass, Intensity fading the whole look, reading
/// what can be read, and versions synced ahead of the edits on them.
final class RefinedStockTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("RefinedStockTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: Versions

    func testAVersionIsNamedByItsSettings() throws {
        let stock = UUID()
        let a = StockVersion(stock: stock, base: "classic", baseAmount: 0.8, studio: Self.stockStudio)
        let b = StockVersion(stock: stock, base: "classic", baseAmount: 0.8, studio: Self.stockStudio)
        XCTAssertEqual(a.id, b.id, "the same settings, the same version")
        XCTAssertEqual(a.id.count, 32)
        XCTAssertNotEqual(a.id, StockVersion(stock: stock, base: "classic", baseAmount: 0.7, studio: Self.stockStudio).id)
        XCTAssertNotEqual(a.id, StockVersion(stock: UUID(), base: "classic", baseAmount: 0.8, studio: Self.stockStudio).id)
        var other = Self.stockStudio
        other.density = 0.1
        XCTAssertNotEqual(a.id, StockVersion(stock: stock, base: "classic", baseAmount: 0.8, studio: other).id)

        let data = try LibraryCoding.encoder().encode(a)
        let read = try LibraryCoding.decoder().decode(StockVersion.self, from: data)
        XCTAssertEqual(read, a)
        XCTAssertEqual(StockVersion(stock: read.stock, base: read.base, baseAmount: read.baseAmount, studio: read.studio).id,
                       a.id, "read back, its settings hash to the same id")
        XCTAssertLessThan(data.count, 5000, "a version is its settings: \(data.count) bytes")
    }

    /// Format 2 added the wheels: a version without them is written as before (format 1, no
    /// `grading`), so its id doesn't move; one with them is format 2, which a format-1 app can't render.
    func testAVersionsWheels() throws {
        let stock = UUID()
        let plain = StockVersion(stock: stock, base: "classic", baseAmount: 0.8, studio: Self.stockStudio)
        XCTAssertEqual(plain.format, 1)
        let plainJSON = try XCTUnwrap(String(data: try LibraryCoding.encoder().encode(plain), encoding: .utf8))
        XCTAssertFalse(plainJSON.contains("grading"))

        var grading = ColorGrading()
        grading.shadows = .init(hue: 200, saturation: 0.3, luminance: -0.1)
        let wheels = StockVersion(stock: stock, base: "classic", baseAmount: 0.8, studio: Self.stockStudio, grading: grading)
        XCTAssertEqual(wheels.format, 2)
        XCTAssertNotEqual(wheels.id, plain.id)
        XCTAssertTrue(wheels.isReadable)
        XCTAssertEqual(wheels.parts.last, "wheels")
        let read = try LibraryCoding.decoder().decode(StockVersion.self, from: try LibraryCoding.encoder().encode(wheels))
        XCTAssertEqual(read, wheels)
        XCTAssertEqual(StockVersion(stock: stock, base: "classic", baseAmount: 0.8, studio: read.studio, grading: read.grading).id,
                       wheels.id)

        var faded = grading.faded(0.5)
        XCTAssertEqual(faded.shadows.saturation, 0.15, accuracy: 1e-12)
        XCTAssertEqual(faded.shadows.hue, 200)
        faded = grading.faded(0)
        XCTAssertTrue(faded.isNeutral, "at Intensity 0 the stock's wheels do nothing")
    }

    /// The tone curves: an S on Luma, the blue channel lifted. The kernel matches its reference;
    /// Luma keeps a colour's channel ratios; at strength 0 nothing changes.
    func testToneCurves() throws {
        var tones = ToneCurves()
        tones[.luma] = ColorCurve(points: [.init(x: 0, y: 0), .init(x: 0.25, y: -0.1), .init(x: 0.75, y: 0.1), .init(x: 1, y: 0)])
        tones[.blue] = ColorCurve(points: [.init(x: 0, y: 0), .init(x: 0.5, y: 0.2), .init(x: 1, y: 0)])
        XCTAssertFalse(tones.isIdentity)
        let colours: [SIMD3<Double>] = [[0.2, 0.2, 0.2], [0.8, 0.3, 0.1], [0.1, 0.5, 0.9], [0.95, 0.95, 0.9], [0.02, 0.01, 0.03]]
        for c in colours {
            let image = CIImage(color: CIColor(red: c.x, green: c.y, blue: c.z, colorSpace: SRGB.extended)!)
                .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
            let out = tones.apply(image)
            // `pixels` reads sRGB-encoded, as the curves work.
            let px = ZoomedRenderTests.pixels(out, image.extent)
            let got = SIMD3(Double(px[0]), Double(px[1]), Double(px[2]))
            let want = tones.reference(encoded: c)
            XCTAssertLessThan(simd_length(got - want), 0.01, "\(c): \(got) against \(want)")
            XCTAssertGreaterThan(simd_length(want - c), 0.001, "the curves change \(c)")
            XCTAssertEqual(tones.reference(encoded: c, strength: 0), c)
        }
        // Luma alone keeps the channels' ratios.
        var luma = ToneCurves()
        luma[.luma] = tones[.luma]
        let o = luma.reference(encoded: [0.6, 0.3, 0.15])
        XCTAssertEqual(o.x / o.y, 2, accuracy: 1e-9)
        XCTAssertEqual(o.y / o.z, 2, accuracy: 1e-9)
        let red = CIImage(color: .red)
        XCTAssertTrue(ToneCurves().apply(red) === red)
        XCTAssertTrue(tones.apply(red, strength: 0) === red)

        let version = StockVersion(stock: UUID(), base: "classic", baseAmount: 1, studio: ColorStudio(), tones: tones)
        XCTAssertEqual(version.format, 2)
        XCTAssertEqual(version.parts, ["tone curves"])
        let read = try LibraryCoding.decoder().decode(StockVersion.self, from: try LibraryCoding.encoder().encode(version))
        XCTAssertEqual(read.tones, tones)
        XCTAssertEqual(StockVersion(stock: read.stock, base: read.base, baseAmount: 1, studio: ColorStudio(), tones: read.tones).id,
                       version.id)
    }

    /// A Luma curve pulled hard down in the shadows takes them to black, never below (a negative
    /// luma would flip the colour).
    func testLumaNeverGoesBelowBlack() {
        var tones = ToneCurves()
        tones[.luma] = ColorCurve(points: [.init(x: 0, y: 0), .init(x: 0.15, y: -1), .init(x: 1, y: 0)])
        let out = tones.reference(encoded: [0.2, 0.15, 0.1])
        XCTAssertGreaterThanOrEqual(out.min(), 0, "\(out)")
    }

    /// A refined stock's tone curves and wheels come before the photo's Vibrance and Saturation:
    /// the stock's look is the same under any photo's settings.
    func testAStocksOwnGoesBeforeThePhotos() throws {
        var tones = ToneCurves()
        tones[.red] = ColorCurve(points: [.init(x: 0, y: 0), .init(x: 0.5, y: 0.3), .init(x: 1, y: 0)])
        let version = StockVersion(stock: UUID(), base: "classic", baseAmount: 1, studio: ColorStudio(), tones: tones)
        RefinedStocks.shared.register(version)
        var s = StockChoice.refined(version.id).applied(to: EditSettings())
        (s.grain, s.halation, s.vignette) = (0, 0, 0)
        s.saturation = 0.5
        let image = CIImage(color: CIColor(red: 0.5, green: 0.35, blue: 0.3, colorSpace: SRGB.extended)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        let got = ZoomedRenderTests.pixels(EditRenderer.colourAndEffects(image, settings: s, refined: version, monochrome: false),
                                           image.extent)
        let want = ZoomedRenderTests.pixels(tones.apply(image).applyingFilter("CIColorControls",
                                                                              parameters: [kCIInputSaturationKey: 1.5]), image.extent)
        for i in 0..<3 { XCTAssertEqual(got[i], want[i], accuracy: 0.002, "channel \(i)") }
    }

    /// A refined stock's wheels render before the photo's, faded by the photo's Intensity.
    func testAStocksWheelsRender() throws {
        var grading = ColorGrading()
        grading.midtones = .init(hue: 30, saturation: 0.5, luminance: 0.2)
        let version = StockVersion(stock: UUID(), base: "classic", baseAmount: 1, studio: ColorStudio(), grading: grading)
        let plain = StockVersion(stock: version.stock, base: "classic", baseAmount: 1, studio: ColorStudio())
        RefinedStocks.shared.register(version)
        RefinedStocks.shared.register(plain)
        let grey = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4)).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        func render(_ v: StockVersion, amount: Double) -> SIMD3<Double> {
            var s = StockChoice.refined(v.id).applied(to: EditSettings())
            s.stockAmount = amount
            let out = EditRenderer.colourAndEffects(grey, settings: s, refined: v, monochrome: false)
            let p = ZoomedRenderTests.pixels(out, grey.extent)
            return SIMD3(Double(p[0]), Double(p[1]), Double(p[2]))
        }
        XCTAssertGreaterThan(simd_length(render(version, amount: 1) - render(plain, amount: 1)), 0.02, "the wheels tint it")
        XCTAssertLessThan(simd_length(render(version, amount: 0) - render(plain, amount: 0)), 1e-4, "faded out at 0")
    }

    func testSharedRecordNames() {
        let id = UUID(), version = String(repeating: "ab", count: 16)
        for record in [SharedRecord.preset(id), .refinedStock(id), .stockVersion(version)] {
            XCTAssertEqual(SharedRecord(fileName: record.fileName), record, record.fileName)
        }
        XCTAssertNil(SharedRecord(fileName: "stockversion-xyz.json"))
        XCTAssertNil(SharedRecord(fileName: "palette-\(id.uuidString).json"), "a kind from a newer app is left alone")
    }

    // MARK: One pass

    /// A flat linear sRGB colour through the stock's settings and the photo's, read back linear.
    func kernel(_ c: SIMD3<Double>, stock: ColorStudio?, strength: Double, photo: ColorStudio?) -> SIMD3<Double> {
        ColorStudioTests.kernel(c) { ColorStudio.apply($0, stock: stock, strength: strength, photo: photo) }
    }

    func testStackedKernelMatchesReference() {
        for strength in [1, 0.6, 0] {
            for c in ColorStudioTests.colours {
                let expected = ColorStudio.reference(linear: c, stock: Self.stockStudio, strength: strength, photo: Self.photoStudio)
                let got = kernel(c, stock: Self.stockStudio, strength: strength, photo: Self.photoStudio)
                for i in 0..<3 {
                    XCTAssertEqual(got[i], expected[i], accuracy: 0.006 * max(1, c.max()), "\(c) at \(strength), channel \(i)")
                }
            }
        }
    }

    /// On a flat colour (its guide is itself) one pass is exactly the two in turn; at Intensity 0
    /// only the photo's settings apply.
    func testStackingIsTheStocksThenThePhotos() {
        for c in ColorStudioTests.colours {
            let one = ColorStudio.reference(linear: c, stock: Self.stockStudio, photo: Self.photoStudio)
            let two = Self.photoStudio.reference(linear: Self.stockStudio.reference(linear: c))
            XCTAssertLessThan(simd_length(one - two), 1e-9, "\(c)")
            let none = ColorStudio.reference(linear: c, stock: Self.stockStudio, strength: 0, photo: Self.photoStudio)
            XCTAssertLessThan(simd_length(none - Self.photoStudio.reference(linear: c)), 1e-9, "\(c)")
        }
        let red = CIImage(color: .red)
        XCTAssertTrue(ColorStudio.apply(red, stock: nil, photo: nil) === red, "nothing to do: the image itself")
        XCTAssertTrue(ColorStudio.apply(red, stock: Self.stockStudio, strength: 0, photo: nil) === red)
    }

    /// The plan's check of the one blur: the photo's half reads the blurred copy carried through
    /// the stock's half, where two passes would blur the stock's result. Measured on the test
    /// landscape (768 px), sRGB-encoded.
    func testOnePassIsCloseToTwo() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "scene-landscape", withExtension: "jpg", subdirectory: "Fixtures"))
        let image = try XCTUnwrap(CIImage(contentsOf: url))
        let one = ColorStudio.apply(image, stock: Self.stockStudio, photo: Self.photoStudio)
        let two = Self.photoStudio.apply(Self.stockStudio.apply(image))
        let e = image.extent.integral
        let a = ZoomedRenderTests.pixels(one, e), b = ZoomedRenderTests.pixels(two, e)
        var worst = 0.0, sum = 0.0, over = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            let d = (0..<3).map { abs(Double(a[i + $0]) - Double(b[i + $0])) }.max()!
            worst = max(worst, d)
            sum += d
            if d > 1.0 / 255 { over += 1 }
        }
        let mean = sum / Double(a.count / 4), share = Double(over) / Double(a.count / 4)
        print(String(format: "One pass against two: worst %.4f, mean %.5f, %.2f %% of pixels over 1/255", worst, mean, share * 100))
        XCTAssertLessThan(mean, 1.0 / 255)
        XCTAssertLessThan(worst, 0.1)
    }

    // MARK: Edits on a refined stock

    func testAnEditOnARefinedStock() throws {
        let version = StockVersion(stock: UUID(), base: "classic", baseAmount: 0.8, studio: Self.stockStudio)
        RefinedStocks.shared.register(version)
        var s = EditSettings()
        s = StockChoice.refined(version.id).applied(to: s)
        XCTAssertEqual(s.stock, "refined:\(version.id)")
        XCTAssertEqual(s.stockAmount, 1, "a refined stock starts at full Intensity")
        XCTAssertEqual(StockChoice(s), .refined(version.id))
        XCTAssertEqual(StockChoice(s).intensity, \EditSettings.stockAmount)
        XCTAssertEqual(s.forStorage.version, EditSettings.studioVersion, "saved as 30, so older apps leave it alone")
        XCTAssertFalse(s.isFromNewerApp)
        XCTAssertFalse(s.refinedStockMissing)
        XCTAssertEqual(EditRenderer.refinedStock(s), version)
        s.stockAmount = 0.5
        XCTAssertEqual(StockChoice.refined(version.id).applied(to: s).stockAmount, 0.5, "already chosen: kept")

        let data = try s.encoded()
        XCTAssertEqual(EditSettings.decode(data)?.stock, s.stock)
    }

    func testAVersionNotHereYetIsntANewerApps() {
        var s = EditSettings()
        s.stock = RefinedStocks.stockID(forVersion: String(repeating: "0", count: 31) + "1")
        XCTAssertTrue(s.refinedStockMissing)
        XCTAssertFalse(s.isFromNewerApp, "on its way: the edit opens, shown on Standard meanwhile")
        XCTAssertNil(EditRenderer.refinedStock(s))
        XCTAssertNotNil(EditSettings.opened(s))
    }

    func testAVersionThisAppCantRenderOpensReadOnly() throws {
        let unknownBase = StockVersion(stock: UUID(), base: "a-stock-from-later", baseAmount: 1, studio: Self.stockStudio)
        RefinedStocks.shared.register(unknownBase)
        var s = EditSettings()
        s.stock = RefinedStocks.stockID(forVersion: unknownBase.id)
        XCTAssertTrue(s.isFromNewerApp)

        // A newer format.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: LibraryCoding.encoder().encode(
            StockVersion(stock: UUID(), base: "classic", baseAmount: 1, studio: Self.stockStudio))) as? [String: Any])
        json["format"] = StockVersion.currentFormat + 1
        json["id"] = String(repeating: "f", count: 32)
        let newer = try LibraryCoding.decoder().decode(StockVersion.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(newer.isReadable)
        RefinedStocks.shared.register(newer)
        s.stock = RefinedStocks.stockID(forVersion: newer.id)
        XCTAssertTrue(s.isFromNewerApp)
        XCTAssertNil(EditSettings.opened(s))
    }

    // MARK: Reading what can be read

    func testARangeMissingFieldsOpensWithDefaults() throws {
        let json = #"{"ranges": [{"hue": 400, "saturation": 7, "name": "Odd"}, {"name": "No hue"}, 5,"#
            + #" {"hue": 30, "width": "wide"}], "curves": {"hueSat": {"points": [{"x": 0.2, "y": 0.5}, {"x": "a"}]},"#
            + #" "hueVsSomething": {"points": []}, "satLum": 3}, "warp": {"1,1": [0.01, 0, 0], "2,9": [1, 1, 1], "3,2": "x"},"#
            + #" "density": "lots"}"#
        let s = try JSONDecoder().decode(ColorStudio.self, from: Data(json.utf8))
        XCTAssertEqual(s.ranges.count, 2, "the range without a hue and the number are left out")
        XCTAssertEqual(s.ranges[0].hue, 40, accuracy: 1e-9, "turned into 0…360")
        XCTAssertEqual(s.ranges[0].saturation, 1, "held to its range")
        XCTAssertEqual(s.ranges[0].width, 15, "missing: the default")
        XCTAssertEqual(s.ranges[1].width, 15, "unreadable: the default")
        XCTAssertEqual(s[.hueSat].points.count, 1)
        XCTAssertTrue(s[.satLum].points.isEmpty)
        XCTAssertEqual(s.warp.movedNodes, 1)
        XCTAssertEqual(s.density, 0)

        // In an edit, a studio that isn't even an object doesn't stop it opening.
        var edit = try XCTUnwrap(JSONSerialization.jsonObject(with: EditSettings().encoded()) as? [String: Any])
        edit["studio"] = "garbage"
        XCTAssertNotNil(EditSettings.decode(try JSONSerialization.data(withJSONObject: edit)))
        edit["studio"] = try JSONSerialization.jsonObject(with: Data(json.utf8))
        XCTAssertEqual(EditSettings.decode(try JSONSerialization.data(withJSONObject: edit))?.colorStudio.ranges.count, 2)
    }

    // MARK: Library

    func testARefinedStockMadeOnOneDeviceReachesTheOther() async throws {
        let (mac, _) = try library("MacBook"), (phone, _) = try library("iPhone")
        let made = try await mac.createRefinedStock(name: "Soft Classic", base: "classic", baseAmount: 0.8,
                                                    studio: Self.stockStudio)
        XCTAssertEqual(made.stock.version, made.version.id)

        RefinedStocks.shared.removeAll()
        let report = try await phone.reconcile()
        XCTAssertEqual(report.changedRefinedStocks, [made.stock.id])
        XCTAssertEqual(report.arrivedStockVersions, [made.version.id])
        let seen = await phone.refinedStocks()
        XCTAssertEqual(seen, [made.stock])
        let version = await phone.stockVersion(made.version.id)
        XCTAssertEqual(version, made.version)
        XCTAssertEqual(RefinedStocks.shared.version(made.version.id), made.version, "registered for the renderer")
        XCTAssertEqual(RefinedStocks.shared.name(ofVersion: made.version.id), "Soft Classic")

        // A relaunch reads them from the catalog.
        try await phone.save()
        RefinedStocks.shared.removeAll()
        let (again, _) = try library("iPhone")
        let kept = await again.refinedStocks()
        XCTAssertEqual(kept, [made.stock])
        XCTAssertEqual(RefinedStocks.shared.version(made.version.id), made.version)
    }

    func testSavingMakesANewVersionAndPhotosStayUntilUpdated() async throws {
        let (mac, _) = try library("MacBook")
        let made = try await mac.createRefinedStock(name: "Soft", base: "classic", baseAmount: 0.8, studio: Self.stockStudio)
        let kept = try await mac.keep(keepRequest(1))
        let variants = await mac.variants(of: kept.key)
        let variant = try XCTUnwrap(variants.first)
        var s = variant.settings
        s.stock = RefinedStocks.stockID(forVersion: made.version.id)
        _ = try await mac.updateVariant(variant.id, of: kept.key, settings: s)

        let same = try await mac.saveRefinedStock(made.stock.id, base: "classic", baseAmount: 0.8, studio: Self.stockStudio)
        XCTAssertEqual(same.version.id, made.version.id, "unchanged: no new version")
        var studio = Self.stockStudio
        studio.density = -0.2
        clock.advance(1)
        let saved = try await mac.saveRefinedStock(made.stock.id, base: "classic", baseAmount: 0.8, studio: studio)
        XCTAssertNotEqual(saved.version.id, made.version.id)
        XCTAssertEqual(saved.stock.version, saved.version.id, "the name points at the latest")
        let older = await mac.onOlderVersions(of: made.stock.id)
        XCTAssertEqual(older.variants, [VariantRef(key: kept.key, id: variant.id)])
        let onPhoto = await mac.variant(variant.id, of: kept.key)?.settings.refinedVersion
        XCTAssertEqual(onPhoto, made.version.id, "the photo stays on its version")

        clock.advance(1)
        try await mac.deleteRefinedStock(made.stock.id)
        let live = await mac.refinedStocks()
        XCTAssertTrue(live.isEmpty)
        let versions = [await mac.stockVersion(made.version.id), await mac.stockVersion(saved.version.id)]
        XCTAssertEqual(versions.compactMap { $0 }.count, 2, "deleting hides the name; the versions stay")
    }

    /// The update prompt's yes: photos and presets on an older version move to the latest, their
    /// other settings and the photos on other stocks untouched, and one undo takes it back.
    func testUpdatingMovesPhotosAndPresetsToTheLatestVersion() async throws {
        let (mac, _) = try library("MacBook")
        let made = try await mac.createRefinedStock(name: "Soft", base: "classic", baseAmount: 0.8, studio: Self.stockStudio)
        let first = RefinedStocks.stockID(forVersion: made.version.id)
        let one = try await mac.keep(keepRequest(1)), two = try await mac.keep(keepRequest(2))
        let variants = [await mac.variants(of: one.key).first, await mac.variants(of: two.key).first].compactMap { $0 }
        XCTAssertEqual(variants.count, 2)
        var onStock = variants[0].settings
        onStock.stock = first
        onStock.stockAmount = 0.6
        _ = try await mac.updateVariant(variants[0].id, of: one.key, settings: onStock, auto: .some(onStock))
        var elsewhere = variants[1].settings
        elsewhere.stock = "portra400"
        _ = try await mac.updateVariant(variants[1].id, of: two.key, settings: elsewhere)
        let preset = try await mac.createPreset(name: "Soft look", choices: .defaults, edit: CopiedEdit(settings: onStock))

        var studio = Self.stockStudio
        studio.density = -0.2
        clock.advance(1)
        let saved = try await mac.saveRefinedStock(made.stock.id, base: "classic", baseAmount: 0.8, studio: studio)
        let latest = RefinedStocks.stockID(forVersion: saved.version.id)
        let asked = await mac.onOlderVersions(of: made.stock.id)
        XCTAssertEqual(asked.variants, [VariantRef(key: one.key, id: variants[0].id)])
        XCTAssertEqual(asked.presets, [preset.id], "the prompt counts presets too")

        clock.advance(1)
        let edit = await mac.updateToLatestVersion(of: made.stock.id)
        XCTAssertEqual(edit.writes.count, 1)
        XCTAssertEqual(edit.presetWrites.count, 1)
        XCTAssertTrue(edit.skipped.isEmpty)
        let found = await mac.variant(variants[0].id, of: one.key)
        let moved = try XCTUnwrap(found)
        XCTAssertEqual(moved.settings.stock, latest)
        XCTAssertEqual(moved.settings.stockAmount, 0.6, "Intensity kept")
        XCTAssertEqual(moved.auto?.stock, latest, "its Auto baseline too")
        let untouched = await mac.variant(variants[1].id, of: two.key)?.settings.stock
        XCTAssertEqual(untouched, "portra400")
        let presetStock = await mac.preset(preset.id)?.edit.settings.stock
        XCTAssertEqual(presetStock, latest)
        let nothingLeft = await mac.onOlderVersions(of: made.stock.id)
        XCTAssertTrue(nothingLeft.variants.isEmpty && nothingLeft.presets.isEmpty)

        clock.advance(1)
        let left = await mac.undo(edit)
        XCTAssertTrue(left.isEmpty)
        let back = await mac.variant(variants[0].id, of: one.key)?.settings.stock
        XCTAssertEqual(back, first)
        let presetBack = await mac.preset(preset.id)?.edit.settings.stock
        XCTAssertEqual(presetBack, first)
    }

    /// A version that didn't reach the store holds back the photos' records, so no device sees an
    /// edit before the version it's on.
    func testPhotosWaitForTheirVersion() async throws {
        let (mac, gate) = try library("MacBook")
        let kept = try await mac.keep(keepRequest(1))
        let variants = await mac.variants(of: kept.key)
        let variant = try XCTUnwrap(variants.first)
        await gate.setFailSharedWrites(true)
        let made = try await mac.createRefinedStock(name: "Soft", base: "classic", baseAmount: 0.8, studio: Self.stockStudio)
        var s = variant.settings
        s.stock = RefinedStocks.stockID(forVersion: made.version.id)
        _ = try await mac.updateVariant(variant.id, of: kept.key, settings: s)
        let stored = try await store.device().read(.variant(variant.id), of: kept)
        let storedStock = try stored.map { try LibraryCoding.decoder().decode(Variant.self, from: $0).settings.stock }
        XCTAssertNotEqual(storedStock, s.stock, "the edit waits")

        await gate.setFailSharedWrites(false)
        let left = await mac.flushOutbox()
        XCTAssertEqual(left, 0)
        let now = try await store.device().read(.variant(variant.id), of: kept)
        XCTAssertEqual(try now.map { try LibraryCoding.decoder().decode(Variant.self, from: $0).settings.stock }, s.stock)
    }

    /// The Refinery's draft is a version made on the Mac alone, which the photo points at; saving
    /// writes the same version (the same id), so the photo stays on what it showed.
    func testSavingADraftKeepsItsVersion() async throws {
        let (mac, _) = try library("MacBook")
        var grading = ColorGrading()
        grading.highlights = .init(hue: 60, saturation: 0.2, luminance: 0)
        let id = UUID()
        let draft = StockVersion(stock: id, base: "classic", baseAmount: 0.9, studio: Self.stockStudio, grading: grading)
        let made = try await mac.createRefinedStock(id: id, name: "Mine", base: "classic", baseAmount: 0.9,
                                                     studio: Self.stockStudio, grading: grading)
        XCTAssertEqual(made.stock.id, id)
        XCTAssertEqual(made.version.id, draft.id)
        let stored = await mac.stockVersion(draft.id)
        XCTAssertEqual(stored?.grading, grading)

        var studio = Self.stockStudio
        studio.density = -0.2
        let next = StockVersion(stock: id, base: "classic", baseAmount: 0.9, studio: studio, grading: grading)
        let saved = try await mac.saveRefinedStock(id, base: "classic", baseAmount: 0.9, studio: studio, grading: grading)
        XCTAssertEqual(saved.version.id, next.id)
        XCTAssertEqual(saved.stock.version, next.id)
    }

    func testARefinedStockStartsFromABuiltInStock() async throws {
        let (mac, _) = try library("MacBook")
        do {
            _ = try await mac.createRefinedStock(name: "X", base: "refined:abc", baseAmount: 1, studio: Self.stockStudio)
            XCTFail("a refined stock can't start from another")
        } catch {
            XCTAssertEqual(error as? LibraryError, .unknownStock("refined:abc"))
        }
    }

    // MARK: Helpers

    static let stockStudio: ColorStudio = {
        var s = ColorStudio()
        var blue = ColorRange.Preset.blue.range
        (blue.hueShift, blue.saturation, blue.lightness) = (-0.2, 0.3, -0.3)
        var orange = ColorRange.Preset.orange.range
        orange.saturation = -0.2
        s.ranges = [blue, orange]
        s[.hueSat] = ColorCurve(points: [.init(x: 0.35, y: -0.3), .init(x: 0.6, y: 0.2)])
        s.warp[ColorWarp.Node(spoke: 8, ring: 2)] = [0.01, -0.02, 0.1]
        s.density = 0.3
        s.master = .init(hue: 200, saturation: 0.05, luminance: 0)
        return s
    }()

    static let photoStudio: ColorStudio = {
        var s = ColorStudio()
        var skin = ColorRange.Preset.skin.range
        (skin.hueUniformity, skin.lightness) = (0.5, 0.15)
        var sky = ColorRange.Preset.blue.range
        sky.saturation = 0.4
        s.ranges = [skin, sky]
        s[.satLum] = ColorCurve(points: [.init(x: 0, y: 0), .init(x: 1, y: -0.3)])
        return s
    }()

    func library(_ name: String) throws -> (LightsmithLibrary, GatedStore) {
        let gate = GatedStore(store.device())
        let library = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("\(name)-catalog"),
                                            device: DeviceID(name: name), now: clock.read)
        return (library, gate)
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
