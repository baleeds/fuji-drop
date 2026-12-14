import CoreImage
import XCTest
@testable import LightsmithKit

final class SubjectMattingTests: XCTestCase {
    /// A disc: sure inside beyond 3 % of the long edge in from its edge, sure outside beyond 1.5 %
    /// out, unsure between.
    func testTheTrimapsBandIsThreePercentInAndOneAndAHalfOut() {
        let size = 1000.0, r = 300.0
        let disc = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: 500, y: 500), "inputRadius0": r - 0.5, "inputRadius1": r + 0.5,
            "inputColor0": CIColor.white, "inputColor1": CIColor.black,
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
        let (sureIn, sureOut) = SubjectMatting.sure(disc, longEdge: size)
        let tri = SubjectMatting.trimap(sureIn: sureIn, sureOut: sureOut)
        func value(_ x: Double) -> Double { Double(EditRenderer.mean(tri.cropped(to: CGRect(x: x, y: 500, width: 1, height: 1)))) }
        // Along the centre row, from the centre outward: the edge at 800.
        XCTAssertEqual(value(500), 1, accuracy: 0.01)
        XCTAssertEqual(value(800 - 30 - 3), 1, accuracy: 0.01)
        XCTAssertEqual(value(800 - 30 + 3), 0.5, accuracy: 0.01)
        XCTAssertEqual(value(800 + 15 - 3), 0.5, accuracy: 0.01)
        XCTAssertEqual(value(800 + 15 + 3), 0, accuracy: 0.01)
    }

    /// The people from the Subject's matte: where a person is the Subject (and within the trimap's
    /// reach outside it, for hair past the masks' edge), the matte; a person who isn't, as they are.
    func testPeopleTakeTheSubjectsMatteWhereTheyAreIt() {
        let e = CGRect(x: 0, y: 0, width: 1000, height: 500)
        func disc(_ x: Double, _ r: Double, _ value: Double = 1) -> CIImage {
            CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: x, y: 250), "inputRadius0": r - 0.5, "inputRadius1": r + 0.5,
                "inputColor0": CIColor(red: value, green: value, blue: value), "inputColor1": CIColor.black,
            ])!.outputImage!.cropped(to: e)
        }
        let a = disc(250, 150), b = disc(750, 150)
        let person = a.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: b])
        // The matte: A with hair a little past its mask's edge (to 160), at half strength, and a
        // hole in its middle where the matte (wrongly) found background.
        let matte = disc(250, 160, 0.5).applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: a])
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey:
                disc(250, 20).applyingFilter("CIColorInvert")])
        let out = EditMasks.person(person, subject: a, matte: matte)
        func value(_ x: Double, _ image: CIImage? = nil) -> Double {
            Double(EditRenderer.mean((image ?? out).cropped(to: CGRect(x: x, y: 250, width: 1, height: 1))))
        }
        XCTAssertEqual(value(250), 0, accuracy: 0.01, "the matte inside the Subject")
        XCTAssertEqual(value(350), 1, accuracy: 0.01)
        XCTAssertGreaterThan(value(405, matte), 0.1)
        XCTAssertEqual(value(405), value(405, matte), accuracy: 0.01, "hair past the edge, within the reach (15 px)")
        XCTAssertEqual(value(750), 1, accuracy: 0.01, "a person who isn't the Subject")
        XCTAssertEqual(value(620), 1, accuracy: 0.01, "their edge as it was")
        XCTAssertEqual(value(500), 0, accuracy: 0.01)
    }

    /// The Subject matted over the half-size decode of real photos (LIGHTSMITH_TEST_RAF or
    /// LIGHTSMITH_ONLY): kept sure where the trimap is, changed in the band; timings, and the mask
    /// and matte written to build/subject-matte for a look.
    func testARealPhotosSubjectIsMatted() throws {
        let urls = AutoReference.selectedRAFs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF or LIGHTSMITH_ONLY.") }
        let matting = SubjectMatting()
        let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../build/subject-matte").standardized
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let masks = try PhotoReading(reference: source).masks
            guard let subject = masks.subject?.subject else { print("MATTE \(url.lastPathComponent): no subject"); continue }
            let half = try ReferenceDecode.mattingDecode(source)
            let guide = EditRenderer.maskGuide(half).insertingIntermediate()
            let laid = EditRenderer.upsample(subject, guide: guide)
            var times: [Double] = []
            var matte: CIImage!
            for _ in 0..<3 {
                let start = Date()
                matte = try matting.matte(laid, over: guide)
                times.append(Date().timeIntervalSince(start))
            }
            XCTAssertEqual(matte.extent, guide.extent.integral)
            let before = MaskPlane.eightBit(laid)!, after = MaskPlane.eightBit(matte)!
            let changed = zip(before.data, after.data).filter { abs(Int($0) - Int($1)) > 8 }.count
            print(String(format: "MATTE %@ %.0f × %.0f: %.2f s first, %.2f s, %.2f s; %.1f %% of pixels moved over 8 levels",
                         url.lastPathComponent, guide.extent.width, guide.extent.height, times[0], times[1], times[2],
                         Double(changed) / Double(after.data.count) * 100))
            XCTAssertGreaterThan(changed, 0)
            let name = url.deletingPathExtension().lastPathComponent
            var images = [("picture", guide), ("mask", laid), ("matte", matte!)]
            if let people = masks.people {
                let person = EditRenderer.upsample(people.person, guide: guide).cropped(to: guide.extent)
                images += [("person", person), ("person-matted", EditMasks.person(person, subject: laid, matte: matte))]
            }
            for (suffix, image) in images {
                try EditRenderer.context.writePNGRepresentation(of: image, to: out.appendingPathComponent("\(name)-\(suffix).png"),
                                                                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            }
        }
    }

    /// The band fitted to the mask: the full one for a disc that keeps plenty sure inside at it
    /// (radius 300 of 1000); narrower for a small one (radius 20, all unsure at the full band),
    /// sure in the middle; none for one too small to keep anything sure (radius 3, under the
    /// least band).
    func testTheBandFitsTheMask() throws {
        let size = 1000.0
        func disc(_ r: Double) -> CIImage {
            CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: 500, y: 500), "inputRadius0": r - 0.5, "inputRadius1": r + 0.5,
                "inputColor0": CIColor.white, "inputColor1": CIColor.black,
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
        }
        func sureMiddle(_ sure: CIImage) -> Double { EditRenderer.mean(sure.cropped(to: CGRect(x: 500, y: 500, width: 1, height: 1))) }
        let large = try XCTUnwrap(SubjectMatting.fitted(disc(300), longEdge: size))
        let full = SubjectMatting.sure(disc(300), longEdge: size)
        XCTAssertEqual(EditRenderer.mean(large.inside), EditRenderer.mean(full.inside), accuracy: 1e-4, "the full band")
        XCTAssertEqual(sureMiddle(SubjectMatting.sure(disc(20), longEdge: size).inside), 0, accuracy: 0.01, "all unsure at the full band")
        let small = try XCTUnwrap(SubjectMatting.fitted(disc(20), longEdge: size))
        XCTAssertEqual(sureMiddle(small.inside), 1, accuracy: 0.01, "sure in its middle")
        XCTAssertNil(SubjectMatting.fitted(disc(3), longEdge: size), "too small to matte")
    }
}
