import CoreImage
@testable import FujiDropKit
import XCTest

final class CubeLUTTests: XCTestCase {
    private func cubeText(size n: Int, title: String? = nil, _ f: (SIMD3<Double>) -> SIMD3<Double> = { $0 }) -> String {
        var lines = ["# test", title.map { "TITLE \"\($0)\"" } ?? "", "LUT_3D_SIZE \(n)", "DOMAIN_MIN 0 0 0", "DOMAIN_MAX 1 1 1"]
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let v = f(SIMD3(Double(r), Double(g), Double(b)) / Double(n - 1))
            lines.append(String(format: "%.6f %.6f %.6f", v.x, v.y, v.z))
        } } }
        return lines.joined(separator: "\n")
    }

    func testParsesTitleAndSize() throws {
        let lut = try CubeLUT(text: cubeText(size: 3, title: "Warm Thing"))
        XCTAssertEqual(lut.title, "Warm Thing")
        XCTAssertEqual(lut.size, 3)
        XCTAssertEqual(lut.colours.count, 27)
        XCTAssertEqual(lut.colours[1], SIMD3(0.5, 0, 0), "red fastest")
    }

    func testRejectsWhatItCantUse() {
        XCTAssertThrowsError(try CubeLUT(text: "LUT_1D_SIZE 2\n0 0 0\n1 1 1")) { XCTAssertEqual($0 as? CubeLUT.ParseError, .oneDimensional) }
        XCTAssertThrowsError(try CubeLUT(text: "LUT_3D_SIZE 2\n0 0 0")) {
            XCTAssertEqual($0 as? CubeLUT.ParseError, .wrongCount(expected: 8, found: 1))
        }
        XCTAssertThrowsError(try CubeLUT(text: cubeText(size: 2).replacingOccurrences(of: "DOMAIN_MAX 1 1 1", with: "DOMAIN_MAX 4 4 4"))) {
            XCTAssertEqual($0 as? CubeLUT.ParseError, .unsupportedDomain)
        }
        XCTAssertThrowsError(try CubeLUT(text: "hello")) { XCTAssertEqual($0 as? CubeLUT.ParseError, .notACube) }
    }

    func testLargeTablesAreResampled() throws {
        let lut = try CubeLUT(text: cubeText(size: 65))
        XCTAssertEqual(lut.size, CubeLUT.resampledSize)
        let n = lut.size
        let i = (20 * n + 7) * n + 30
        XCTAssertEqual(lut.colours[i].x, 30 / Float(n - 1), accuracy: 1e-5)
        XCTAssertEqual(lut.colours[i].y, 7 / Float(n - 1), accuracy: 1e-5)
        XCTAssertEqual(lut.colours[i].z, 20 / Float(n - 1), accuracy: 1e-5)
    }

    func testApplyIdentityAndSwap() throws {
        let image = flat(0.1, 0.3, 0.05)
        let identity = try CubeLUT(text: cubeText(size: 17))
        let same = linearPixel(identity.apply(to: image, amount: 1), x: 10, y: 10)
        XCTAssertEqual(same.x, 0.1, accuracy: 2e-3)
        XCTAssertEqual(same.y, 0.3, accuracy: 3e-3)
        let swap = try CubeLUT(text: cubeText(size: 17) { SIMD3($0.z, $0.y, $0.x) })
        let swapped = linearPixel(swap.apply(to: image, amount: 1), x: 10, y: 10)
        XCTAssertEqual(swapped.x, 0.05, accuracy: 3e-3)
        XCTAssertEqual(swapped.z, 0.1, accuracy: 3e-3)
        let off = linearPixel(swap.apply(to: image, amount: 0), x: 10, y: 10)
        XCTAssertEqual(off.x, 0.1, accuracy: 1e-4)
    }

    func testImportKeepsOneCopyAndRenders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let looks = CustomLooks(directory: dir.appendingPathComponent("Looks"))
        let file = dir.appendingPathComponent("Teal Orange.cube")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try cubeText(size: 9) { SIMD3($0.z, $0.y, $0.x) }.write(to: file, atomically: true, encoding: .utf8)
        let a = try looks.importCube(from: file), b = try looks.importCube(from: file)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.name, "Teal Orange")
        XCTAssertEqual(looks.list(), [a])
        XCTAssertEqual(looks.lut(a.id)?.size, 9)
        // A fresh store over the same folder (next launch) finds it.
        XCTAssertNotNil(CustomLooks(directory: looks.directory).lut(a.id))
        looks.remove(a.id)
        XCTAssertEqual(looks.list(), [])
        XCTAssertNil(looks.lut(a.id))
        // Importing again brings it back, though its absence was remembered.
        _ = try looks.importCube(from: file)
        XCTAssertNotNil(looks.lut(a.id))
    }

    /// Imported again while its file is missing (the index still lists it): the file comes back.
    func testReimportRepairsAMissingFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let looks = CustomLooks(directory: dir.appendingPathComponent("Looks"))
        let file = dir.appendingPathComponent("Look.cube")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try cubeText(size: 5).write(to: file, atomically: true, encoding: .utf8)
        let ref = try looks.importCube(from: file)
        try FileManager.default.removeItem(at: looks.directory.appendingPathComponent("\(ref.id).cube"))
        let fresh = CustomLooks(directory: looks.directory)
        XCTAssertNil(fresh.lut(ref.id), "file gone")
        XCTAssertEqual(try fresh.importCube(from: file), ref)
        XCTAssertNotNil(fresh.lut(ref.id))
        XCTAssertNotNil(CustomLooks(directory: looks.directory).lut(ref.id), "on disk again")
    }

    /// The same table under another name is the same look.
    func testRefsCompareByTable() {
        XCTAssertEqual(CustomLookRef(id: "abc", name: "Teal"), CustomLookRef(id: "abc", name: "Teal Orange"))
        XCTAssertNotEqual(CustomLookRef(id: "abc", name: "Teal"), CustomLookRef(id: "def", name: "Teal"))
        XCTAssertEqual(Look.imported(CustomLookRef(id: "abc", name: "Teal")), .imported(CustomLookRef(id: "abc", name: "Other")))
    }
}
