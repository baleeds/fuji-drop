import CoreImage
@testable import FujiDropKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Face parts on real photos. Set `FUJIDROP_TEST_FACES` to image paths separated by commas (and
/// optionally `FUJIDROP_TEST_OUT` to keep each photo with its parts coloured); skipped otherwise.
/// The topology test always runs.
final class FacePartsTests: XCTestCase {
    func testTopologyOutlinesAreRings() {
        let T = FaceMeshTopology.self
        for ring in [T.faceOval, T.lipsOuter, T.lipsInner, T.leftEye, T.rightEye] {
            XCTAssertEqual(Set(ring).count, ring.count)
            XCTAssertGreaterThanOrEqual(ring.count, 16)
        }
        XCTAssertTrue(T.lipsOuter.contains(61) && T.lipsOuter.contains(291), "mouth corners on the outer ring")
        XCTAssertEqual(T.leftIris.count, 4)
        XCTAssertTrue((T.faceOval + T.lipsOuter + T.leftIris + T.rightBrowLower).allSatisfy { $0 < 478 })
    }

    func testRealPhotos() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["FUJIDROP_TEST_FACES"] else { throw XCTSkip("Set FUJIDROP_TEST_FACES to image paths.") }
        let out = env["FUJIDROP_TEST_OUT"]
        for path in list.split(separator: ",").map(String.init) {
            let cg = try decode(path)
            let started = Date()
            let parts = try XCTUnwrap(FaceParts.measure(cg), "no faces in \(path)")
            print(String(format: "%@: %d faces in %.2f s, parts %@", (path as NSString).lastPathComponent, parts.faces.count,
                         Date().timeIntervalSince(started), parts.masks.keys.map(\.rawValue).sorted().joined(separator: " ")))
            for (i, f) in parts.faces.enumerated() {
                print(String(format: "  face %d: %.0f px wide, roll %.2f, eyes open %.2f, mouth open %.3f",
                             i, f.width, f.roll, f.eyesOpen, f.mouthOpen))
            }
            XCTAssertNotNil(parts.mask(.skin)); XCTAssertNotNil(parts.mask(.lips)); XCTAssertNotNil(parts.mask(.brows))
            if let out { try write(overlay(cg, parts), to: "\(out)/\((path as NSString).lastPathComponent)-faceparts.jpg") }
        }
    }

    /// The same face turned 25°: the eye line in the picture turns with it, so the crop was turned
    /// upright (a wrong sign would turn it 50° off and the landmarks would wander).
    func testTurnedFaceStaysUpright() throws {
        guard let path = ProcessInfo.processInfo.environment["FUJIDROP_TEST_FACES"]?.split(separator: ",").first.map(String.init)
        else { throw XCTSkip("Set FUJIDROP_TEST_FACES to image paths.") }
        let cg = try decode(path)
        let turned = try rotate(cg, degrees: 25)
        let a = try XCTUnwrap(FaceParts.measure(cg)?.faces.max { $0.width < $1.width })
        let b = try XCTUnwrap(FaceParts.measure(turned)?.faces.max { $0.width < $1.width })
        func eyeAngle(_ f: FaceParts.Face) -> Double {
            let l = f.points[FaceMeshTopology.leftIris[0]], r = f.points[FaceMeshTopology.rightIris[0]]
            return atan2(Double(l.y - r.y), Double(l.x - r.x)) * 180 / .pi
        }
        // Rotating the picture counter-clockwise by 25° (y up) turns the eye line by −25° in
        // top-left picture coordinates.
        var change = eyeAngle(b) - eyeAngle(a)
        if change > 180 { change -= 360 } else if change < -180 { change += 360 }
        print(String(format: "eye line %.1f° → %.1f° (change %.1f°)", eyeAngle(a), eyeAngle(b), change))
        XCTAssertEqual(abs(change), 25, accuracy: 3)
        XCTAssertEqual(b.eyesOpen, a.eyesOpen, accuracy: 0.06, "landmarks as good once turned upright")
    }

    /// Skin on faces comes from the face models: the colour rule took in lips and light hair.
    func testSkinIsExactOnFaces() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["FUJIDROP_TEST_FACES"] else { throw XCTSkip("Set FUJIDROP_TEST_FACES to image paths.") }
        for path in list.split(separator: ",").map(String.init) {
            let cg = try decode(path)
            let people = try XCTUnwrap(PeopleMask.measure(cg)), faces = try XCTUnwrap(FaceParts.measure(cg))
            let refined = people.refiningSkin(with: faces, picture: cg)
            /// Share of `b`'s solid middle (above 0.8, away from the soft edges) that `a` mostly covers.
            func share(_ a: CIImage, over b: CIImage) -> Double {
                let e = b.extent, w = Int(e.width), h = Int(e.height)
                let pa = EditRenderer.rgbaFloats(a, bounds: e, colorSpace: nil), pb = EditRenderer.rgbaFloats(b, bounds: e, colorSpace: nil)
                var num = 0.0, den = 0.0
                for i in 0..<(w * h) where pb[i * 4] > 0.8 { den += 1; if pa[i * 4] > 0.5 { num += 1 } }
                return den > 0 ? num / den : 0
            }
            let name = (path as NSString).lastPathComponent
            for (label, part) in [("lips", FaceParts.Part.lips), ("hair", .hair), ("face skin", .skin)] {
                guard let m = faces.mask(part) else { continue }
                let before = share(people.skin, over: m), after = share(refined.skin, over: m)
                print(String(format: "%@ skin over %@: %.2f → %.2f", name, label, before, after))
                if part == .skin { XCTAssertGreaterThan(after, 0.9) } else { XCTAssertLessThan(after, 0.05) }
            }
            if let out = env["FUJIDROP_TEST_OUT"] {
                for (tag, skin) in [("before", people.skin), ("after", refined.skin)] {
                    let picture = CIImage(cgImage: cg)
                    let tinted = EditRenderer.maskOverlay(skin, red: 1, green: 0.45, blue: 0.1, alpha: 0.6).composited(over: picture)
                    try write(tinted.cropped(to: picture.extent), to: "\(out)/\(name)-skin-\(tag).jpg")
                }
            }
        }
    }

    // MARK: Helpers

    /// At the editor's fixed-decode size.
    private func decode(_ path: String) throws -> CGImage {
        let image = try XCTUnwrap(CIImage(contentsOf: URL(fileURLWithPath: path)))
        let k = EditAnalysis.decodeLongEdge / max(image.extent.width, image.extent.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        return try XCTUnwrap(EditRenderer.context.createCGImage(small, from: small.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
    }

    private func rotate(_ cg: CGImage, degrees: Double) throws -> CGImage {
        let image = CIImage(cgImage: cg).transformed(by: CGAffineTransform(rotationAngle: degrees * .pi / 180))
        let shifted = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            .composited(over: CIImage(color: .gray).cropped(to: CGRect(origin: .zero, size: image.extent.size)))
        return try XCTUnwrap(EditRenderer.context.createCGImage(shifted, from: CGRect(origin: .zero, size: image.extent.size).integral,
                                                                format: .RGBA8, colorSpace: SRGB.space))
    }

    private func overlay(_ cg: CGImage, _ parts: FaceParts) -> CIImage {
        let picture = CIImage(cgImage: cg)
        return parts.overlay(over: picture.extent).map { $0.composited(over: picture) } ?? picture
    }

    private func write(_ image: CIImage, to path: String) throws {
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: SRGB.space))
        let d = try XCTUnwrap(CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(d, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(d))
    }
}

/// Closed eyes through `ShotScorer` on real previews. Set `FUJIDROP_TEST_EYES_OPEN` and
/// `FUJIDROP_TEST_EYES_CLOSED` to image paths (comma-separated), each with one main face.
final class EyeOpennessTests: XCTestCase {
    func testRealFrames() throws {
        let env = ProcessInfo.processInfo.environment
        guard let open = env["FUJIDROP_TEST_EYES_OPEN"], let closed = env["FUJIDROP_TEST_EYES_CLOSED"] else {
            throw XCTSkip("Set FUJIDROP_TEST_EYES_OPEN and FUJIDROP_TEST_EYES_CLOSED to image paths.")
        }
        func eyes(_ path: String) throws -> Float {
            let src = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            let face = try XCTUnwrap(ShotScorer.measure(image).faces.max { $0.rect.width < $1.rect.width }, "no face in \(path)")
            let e = try XCTUnwrap(face.eyeOpenness, "no eyes in \(path)")
            print(String(format: "%@: eyes %.2f", (path as NSString).lastPathComponent, e))
            return e
        }
        let threshold = BestShot.FlawThresholds().eyesClosed
        for path in open.split(separator: ",") { XCTAssertGreaterThanOrEqual(try eyes(String(path)), threshold, "\(path) open") }
        for path in closed.split(separator: ",") { XCTAssertLessThan(try eyes(String(path)), threshold, "\(path) closed") }
    }
}
