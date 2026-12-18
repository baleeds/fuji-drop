#if canImport(Vision)
import CoreImage
import Foundation
import XCTest
@testable import LightsmithKit

/// The people split between the faces (`PeopleSplit`, docs/PER-PERSON-PLAN.md M1).
final class PeopleSplitTests: XCTestCase {
    /// Two people side by side, touching (a red top on the left, a blue one on the right), and a
    /// third, apart, whose face wasn't found (green). Pixels, top-left origin.
    static let size = (w: 300, h: 140)
    static let left = CGRect(x: 20, y: 20, width: 90, height: 120)
    static let right = CGRect(x: 110, y: 20, width: 90, height: 120)
    static let faceless = CGRect(x: 230, y: 20, width: 60, height: 120)

    static func picture() throws -> CGImage {
        let (w, h) = (Double(size.w), Double(size.h))
        func block(_ r: CGRect, _ color: CIColor) -> CIImage {
            CIImage(color: color).cropped(to: CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height))
        }
        let image = [block(left, CIColor(red: 0.8, green: 0.2, blue: 0.2)), block(right, CIColor(red: 0.2, green: 0.3, blue: 0.8)),
                     block(faceless, CIColor(red: 0.2, green: 0.7, blue: 0.3))]
            .reduce(CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))) {
                $1.composited(over: $0)
            }
        return try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: SRGB.space))
    }

    /// The person mask: 1 on the three people.
    static func person() -> CIImage {
        var values = [Float](repeating: 0, count: size.w * size.h)
        for r in [left, right, faceless] {
            for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX)..<Int(r.maxX) { values[y * size.w + x] = 1 } }
        }
        return EditRenderer.maskImage(values, width: size.w, height: size.h)
    }

    /// A face at the top of a person: its outline on an ellipse (the rest of the landmarks at its middle).
    static func face(over r: CGRect) -> FaceParts.Face {
        let center = CGPoint(x: r.midX, y: r.minY + 20), rx = 14.0, ry = 18.0
        var points = [CGPoint](repeating: center, count: 478)
        let oval = FaceMeshTopology.faceOval
        for (k, i) in oval.enumerated() {
            let a = Double(k) / Double(oval.count) * 2 * .pi
            points[i] = CGPoint(x: center.x + rx * sin(a), y: center.y - ry * cos(a))
        }
        return .init(bounds: CGRect(x: center.x - rx, y: center.y - ry, width: 2 * rx, height: 2 * ry),
                     roll: 0, eyesOpen: 0.3, mouthOpen: 0, points: points)
    }

    static func faces() -> FaceParts {
        FaceParts(faces: [face(over: left), face(over: right)], masks: [:])
    }

    /// A share's value at a pixel (top-left origin).
    private func value(_ image: CIImage, _ x: Int, _ y: Int) -> Float {
        EditRenderer.rgbaFloats(image, bounds: CGRect(x: x, y: Self.size.h - 1 - y, width: 1, height: 1), colorSpace: nil)[0]
    }

    private func split(found: PeopleFound = PeopleFound()) throws -> PeopleSplit {
        try XCTUnwrap(PeopleSplit.measure(picture: try Self.picture(), person: Self.person(), faces: Self.faces(), found: found))
    }

    /// Each face's share holds its own body, even where the two touch, and they add up to 1.
    func testEachFaceGetsItsBody() throws {
        let split = try split()
        XCTAssertEqual(split.shares.count, 2)
        for share in split.shares { XCTAssertEqual(share.extent, CGRect(x: 0, y: 0, width: Self.size.w, height: Self.size.h)) }
        XCTAssertGreaterThan(value(split.shares[0], 60, 100), 0.9, "the left face's body")
        XCTAssertLessThan(value(split.shares[1], 60, 100), 0.1)
        XCTAssertGreaterThan(value(split.shares[1], 160, 100), 0.9, "the right face's body")
        XCTAssertLessThan(value(split.shares[0], 160, 100), 0.1)
        // Near the seam too, a step in.
        XCTAssertGreaterThan(value(split.shares[0], 100, 120), 0.6)
        XCTAssertGreaterThan(value(split.shares[1], 120, 120), 0.6)
        let both = try XCTUnwrap(split.share(of: [0, 1]))
        XCTAssertEqual(value(both, 60, 100), 1, accuracy: 0.03)
        XCTAssertEqual(value(both, 160, 100), 1, accuracy: 0.03)
        XCTAssertNil(split.share(of: [5]), "no such face")
    }

    /// A person with no face goes to the nearest face; with their instance mask, they're
    /// faceless: no face's share holds them (All alone adjusts them).
    func testAnInstanceWithNoFaceIsNoFacesPerson() throws {
        let grid = PeopleSplit.Grid(width: Self.size.w, height: Self.size.h)
        XCTAssertEqual(grid.scale, 1, "the picture is the grid")
        var instance = [Float](repeating: 0, count: grid.count)
        let r = Self.faceless
        for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX)..<Int(r.maxX) { instance[y * grid.width + x] = 1 } }

        let plain = try split()
        XCTAssertGreaterThan(value(plain.shares[1], 260, 100), 0.9, "without the instance: the nearest face's")
        let withInstance = try split(found: PeopleFound(instances: [instance]))
        XCTAssertLessThan(value(withInstance.shares[1], 260, 100), 0.05, "with it: no face's")
        XCTAssertLessThan(value(withInstance.shares[0], 260, 100), 0.05)
        XCTAssertGreaterThan(value(withInstance.shares[0], 60, 100), 0.9, "the faces keep their own")
    }

    /// A skeleton matches the face its head is in.
    func testPosesMatchTheirFaces() {
        let faces = Self.faces().faces
        func pose(at r: CGRect) -> PeopleFound.Pose {
            let head = CGPoint(x: r.midX, y: r.minY + 20)
            return PeopleFound.Pose(joints: [
                .nose: (head, 0.9), .leftEye: (CGPoint(x: head.x - 5, y: head.y - 4), 0.9),
                .rightEye: (CGPoint(x: head.x + 5, y: head.y - 4), 0.9),
                .leftShoulder: (CGPoint(x: r.minX + 10, y: r.minY + 50), 0.9),
                .rightShoulder: (CGPoint(x: r.maxX - 10, y: r.minY + 50), 0.9),
            ])
        }
        let match = PeopleSplit.match(faces, [pose(at: Self.faceless), pose(at: Self.right), pose(at: Self.left)])
        XCTAssertEqual(match, [0: 2, 1: 1])
    }

    /// The shares are saved with the people's masks and come back the same.
    func testTheSplitIsSaved() throws {
        let split = try split()
        let person = Self.person()
        let people = PeopleMask(person: person, skin: person, personCoverage: 0.3, skinCoverage: 0.3, personTones: .empty)
        let masks = EditMasks(people: people, scene: nil, sceneError: nil, faces: Self.faces(), split: split)
        let source = try ZoomedRenderTests.fixture(width: 300, height: 140)
        let snapshot = try XCTUnwrap(masks.snapshot(of: source))
        XCTAssertEqual(snapshot.planes.keys.filter { $0.hasPrefix("split.") }.sorted(), ["split.0", "split.1"])
        XCTAssertEqual(EditMasks.Snapshot.group(ofKind: "split.1"), "people", "regenerated with the people")
        let restored = try XCTUnwrap(EditMasks(restoring: snapshot)?.split)
        XCTAssertEqual(restored.shares.map(\.extent), split.shares.map(\.extent))
        XCTAssertGreaterThan(value(restored.shares[0], 60, 100), 0.9, "saved whole, not as its red's luma")
        for (x, y) in [(60, 100), (105, 120), (160, 100)] {
            XCTAssertEqual(value(restored.shares[0], x, y), value(split.shares[0], x, y))
            XCTAssertEqual(value(restored.shares[1], x, y), value(split.shares[1], x, y))
        }

        var partial = snapshot
        partial.planes["split.1"] = nil
        XCTAssertNil(EditMasks(restoring: partial)?.split, "all the faces' shares, or none")
    }
}
#endif
