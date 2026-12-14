@testable import LightsmithKit
import ImageIO
import XCTest

/// `Cameras`: how names resolve to a make, body and sensor, and how traits fall through
/// body → sensor → make → generic.
final class CameraProfileTests: XCTestCase {
    private func profile(_ name: String?, make: String? = nil, file: String? = nil) -> CameraProfile {
        Cameras.profile(make: make, model: name, hint: file.flatMap(Cameras.make(forFileName:)))
    }

    // MARK: Fujifilm (as FujiCamera was)

    func testFujifilmModelNameDropsMaker() {
        XCTAssertEqual(profile("X-T1").model, "X-T1")
        XCTAssertEqual(profile("FUJIFILM X-T5").model, "X-T5")
        XCTAssertEqual(profile("Fujifilm X100V").model, "X100V")
        XCTAssertEqual(profile("FUJIFILM GFX 50S II").model, "GFX 50S II")
        XCTAssertEqual(profile("FinePix X100", make: "FUJIFILM").model, "X100")
        XCTAssertEqual(profile("X-T1", make: "FUJIFILM").make?.id, "fujifilm")
    }

    func testXTransBodies() {
        for name in ["X-T1", "X-T2", "X-Pro1", "X-E4", "X-H2S", "X-S10", "X100V", "X100F", "X-M1", "X-M5", "X30"] {
            XCTAssertEqual(profile(name).sensor?.pattern, .xTrans, name)
            XCTAssertEqual(profile(name).linearProcessing, .xTrans, name)
        }
    }

    func testFujifilmBayerBodies() {
        for name in ["X-A5", "X-A10", "X-T100", "X-T200", "X100", "XF10", "GFX 100S", "GFX100 II"] {
            XCTAssertEqual(profile(name).sensor?.pattern, .bayer, name)
            XCTAssertNil(profile(name).linearProcessing, name)
        }
    }

    /// A RAF whose model isn't known: X-Trans, as nearly every current body is.
    func testRAFWithoutModelIsXTrans() {
        let p = profile(nil, file: "DSCF0001.RAF")
        XCTAssertEqual(p.make?.id, "fujifilm")
        XCTAssertEqual(p.linearProcessing, .xTrans)
    }

    /// A device name that isn't a model ("camera") with a RAF: X-Trans, as before.
    func testFujifilmDeviceWithoutModelIsXTrans() {
        let p = profile("camera", file: "DSCF0001.RAF")
        XCTAssertEqual(p.make?.id, "fujifilm")
        XCTAssertEqual(p.linearProcessing, .xTrans)
    }

    /// Another maker's camera named like an X body or a Nikon stays generic.
    func testOtherMakersAreNotPlacedByModelShape() {
        for (make, model) in [("Hasselblad", "X2D 100C"), ("LEICA CAMERA AG", "X2"), ("Panasonic", "DC-S5")] {
            let p = profile(model, make: make)
            XCTAssertNil(p.make, "\(make) \(model)")
            XCTAssertNil(p.linearProcessing)
            XCTAssertEqual(p.startExposure, 0)
        }
    }

    func testHighResolution() {
        XCTAssertTrue(profile("X-T5").isHighResolution)
        XCTAssertTrue(profile("FUJIFILM X-H2").isHighResolution)
        XCTAssertFalse(profile("X-H2S").isHighResolution)
        XCTAssertFalse(profile("X-T1").isHighResolution)
    }

    // MARK: Nikon

    func testNikonNamesWithAndWithoutMaker() {
        for (make, model) in [("NIKON CORPORATION", "NIKON D7200"), (nil, "NIKON D7200"), (nil, "D7200"), ("NIKON", "D7200")] {
            let p = profile(model, make: make)
            XCTAssertEqual(p.make?.id, "nikon", "\(make ?? "-") \(model)")
            XCTAssertEqual(p.model, "D7200")
            XCTAssertEqual(p.body?.model, "D7200")
            XCTAssertEqual(p.sensor?.megapixels, 24)
            XCTAssertEqual(p.displayName, "Nikon D7200")
        }
        for name in ["NIKON Z 6", "D850", "Z6_3", "DF"] {
            XCTAssertEqual(profile(name).make?.id, "nikon", name)
            XCTAssertNil(profile(name).linearProcessing, name)
        }
    }

    func testNEFWithoutModelIsNikon() {
        XCTAssertEqual(profile(nil, file: "DSC_0089.NEF").make?.id, "nikon")
        XCTAssertNil(profile(nil, file: "DSC_0089.NEF").linearProcessing)
    }

    // MARK: Traits

    /// Every Fujifilm starts where the X-T1 was calibrated; the number is Standard's.
    func testFujifilmStartsAtStandardsConstant() {
        XCTAssertEqual(profile("X-T1").startExposure, StockLibrary.startExposure, accuracy: 1e-9)
        XCTAssertEqual(profile("X-T5").startExposure, StockLibrary.startExposure, accuracy: 1e-9)
        XCTAssertEqual(profile("X-T1").noise(iso: 3200), NoiseTuning.xT1.start(iso: 3200))
    }

    /// Nikon has no traits yet: Core Image's brightness and noise defaults.
    func testNikonFallsThroughToGeneric() {
        let p = profile("D7200")
        XCTAssertEqual(p.startExposure, 0)
        XCTAssertNil(p.noise(iso: 3200))
        XCTAssertEqual(p.detailNoise, .standard)
    }

    func testUnknownCameraIsGeneric() {
        let p = profile("ILCE-7M4", make: "SONY")
        XCTAssertNil(p.make)
        XCTAssertNil(p.linearProcessing)
        XCTAssertEqual(p.startExposure, 0)
        XCTAssertEqual(p.displayName, "ILCE-7M4")
    }

    /// The most specific layer wins: body over sensor over make.
    func testTraitsFallThroughBodySensorMake() {
        let sensor = Sensor(id: "s", pattern: .bayer, traits: CameraTraits(startExposure: 0.5, detailNoise: DetailNoise(cleanISO: 1600, noisyISO: 12800, noisyShare: 0.3)))
        let body = Body("B1", sensor: sensor, traits: CameraTraits(startExposure: 0.25))
        let make = Make(id: "m", displayName: "M", names: ["M"], showsNameWithModel: true, rawExtensions: [],
                        normalize: { $0 }, recognizes: { _ in false }, bodies: [body], sensorFor: { _ in Sensor(id: "plain", pattern: .bayer) },
                        traits: CameraTraits(startExposure: 1, noise: NoiseTuning.xT1))
        let p = make.profile(model: "B1")
        XCTAssertEqual(p.startExposure, 0.25, "body")
        XCTAssertEqual(p.detailNoise.cleanISO, 1600, "sensor")
        XCTAssertEqual(p.noise(iso: 800), NoiseTuning.xT1.start(iso: 800), "make")
        XCTAssertEqual(make.profile(model: "other").startExposure, 1, "an unlisted body: the make's")
    }

    /// From a file's ImageIO properties, as the culling model reads a preview.
    func testFromProperties() {
        let props: [String: Any] = [kCGImagePropertyTIFFDictionary as String: [
            kCGImagePropertyTIFFMake as String: "NIKON CORPORATION", kCGImagePropertyTIFFModel as String: "NIKON D5200"]]
        XCTAssertEqual(Cameras.profile(properties: props).displayName, "Nikon D5200")
        XCTAssertEqual(Cameras.profile(properties: [:], hint: Cameras.fujifilm).make?.id, "fujifilm")
    }

    /// The sample files, when they're there.
    func testSampleFiles() throws {
        let urls = FilmPathProbeTests.rafs(in: "samples", extensions: ["RAF", "NEF"])
        guard !urls.isEmpty else { throw XCTSkip("No samples.") }
        for url in urls {
            let p = Cameras.profile(of: url)
            switch url.pathExtension.uppercased() {
            case "RAF": XCTAssertEqual(p.model, "X-T1", url.lastPathComponent)
            default: XCTAssertTrue(["D5200", "D7200"].contains(p.body?.model ?? ""), url.lastPathComponent)
            }
        }
    }
}
