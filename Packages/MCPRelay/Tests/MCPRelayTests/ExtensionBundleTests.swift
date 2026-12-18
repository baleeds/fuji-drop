import Foundation
@testable import MCPRelay
import XCTest

final class ExtensionBundleTests: XCTestCase {
    private let tools = [ExtensionBundle.Tool(name: "get_photo", description: "The photo open"),
                         ExtensionBundle.Tool(name: "render", description: "The picture")]

    func testCRC32() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum(Data()), 0)
    }

    func testManifest() throws {
        let data = ExtensionBundle.manifest(version: "1.2", tools: tools, hasIcon: true)
        let m = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(m["manifest_version"] as? String, "0.3")
        XCTAssertEqual(m["name"] as? String, "lightsmith")
        XCTAssertEqual(m["version"] as? String, "1.2.0")
        XCTAssertEqual(m["icon"] as? String, "icon.png")
        XCTAssertEqual((m["author"] as? [String: Any])?["name"] as? String, "Lightsmith")
        let server = try XCTUnwrap(m["server"] as? [String: Any])
        XCTAssertEqual(server["type"] as? String, "binary")
        XCTAssertEqual(server["entry_point"] as? String, "server/lightsmith-mcp")
        let config = try XCTUnwrap(server["mcp_config"] as? [String: Any])
        XCTAssertEqual(config["command"] as? String, "${__dirname}/server/lightsmith-mcp")
        XCTAssertEqual((m["tools"] as? [[String: String]])?.map { $0["name"] }, ["get_photo", "render"])
        XCTAssertEqual((m["compatibility"] as? [String: Any])?["platforms"] as? [String], ["darwin"])

        let iconless = try XCTUnwrap(JSONSerialization.jsonObject(
            with: ExtensionBundle.manifest(version: "1", tools: [], hasIcon: false)) as? [String: Any])
        XCTAssertNil(iconless["icon"])
    }

    func testSemver() {
        XCTAssertEqual(ExtensionBundle.semver("1.0"), "1.0.0")
        XCTAssertEqual(ExtensionBundle.semver("2"), "2.0.0")
        XCTAssertEqual(ExtensionBundle.semver("1.2.3.4"), "1.2.3")
        XCTAssertEqual(ExtensionBundle.semver("dev"), "0.0.0")
        XCTAssertEqual(ExtensionBundle.semver("1.4b2"), "1.4.0")
    }

    func testTheSameFilesMakeTheSameBytes() {
        let a = ExtensionBundle.make(version: "1.0", tools: tools, helper: Data([1, 2, 3]), icon: nil)
        let b = ExtensionBundle.make(version: "1.0", tools: tools, helper: Data([1, 2, 3]), icon: nil)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.prefix(4), Data([0x50, 0x4B, 0x03, 0x04]))
    }

    #if os(macOS)
    /// Unpacked by macOS's own tool: every file there, the helper still executable.
    func testUnpacksWithTheHelperExecutable() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ExtensionBundleTests-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let helper = Data("#!/bin/sh\necho hi\n".utf8), icon = Data([0x89, 0x50, 0x4E, 0x47])
        let bundle = dir.appendingPathComponent("Lightsmith.mcpb")
        try ExtensionBundle.make(version: "1.0", tools: tools, helper: helper, icon: icon).write(to: bundle)

        let out = dir.appendingPathComponent("out")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", bundle.path, out.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)

        let unpackedHelper = out.appendingPathComponent("server/lightsmith-mcp")
        XCTAssertEqual(try Data(contentsOf: unpackedHelper), helper)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("icon.png")), icon)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("manifest.json"))))
        let mode = try fm.attributesOfItem(atPath: unpackedHelper.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o755)
        XCTAssertTrue(fm.isExecutableFile(atPath: unpackedHelper.path))
        let manifestMode = try fm.attributesOfItem(atPath: out.appendingPathComponent("manifest.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(manifestMode, 0o644)

        // And zip's own check finds nothing wrong (CRCs, offsets).
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-tq", bundle.path]
        unzip.standardOutput = FileHandle.nullDevice
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
    }
    #endif
}
