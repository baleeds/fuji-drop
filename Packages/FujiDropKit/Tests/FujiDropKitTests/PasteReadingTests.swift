@testable import FujiDropKit
import XCTest

/// Targets read for a paste outside the editor (docs/PRESETS-PLAN.md, B3), and the spike:
/// seconds per photo on this Mac. On sample RAWs: `FUJIDROP_RAF_DIR` names a folder of them
/// (`PASTE_COUNT` how many, default 6). Run optimised:
/// `FUJIDROP_RAF_DIR=~/code/fuji-drop/samples tools/auto-tests.sh PasteReadingTests`.
final class PasteReadingTests: XCTestCase {
    var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("PasteReadingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    /// Three passes over the same keepers, as a paste meets them:
    /// 1. new keepers: masks measured and saved, then Auto;
    /// 2. masks saved, no baseline (opened before, Auto never run): Auto alone;
    /// 3. a baseline already there: nothing runs but the header and the saved masks.
    func testSpikeSecondsPerPhoto() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["FUJIDROP_RAF_DIR"] else { throw XCTSkip("Set FUJIDROP_RAF_DIR to a folder of RAWs.") }
        let count = Int(env["PASTE_COUNT"] ?? "") ?? 6
        let files = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: (folder as NSString).expandingTildeInPath),
                                                                   includingPropertiesForKeys: nil)) ?? [])
            .filter { ["RAF", "NEF"].contains($0.pathExtension.uppercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let rafs = files.filter { $0.pathExtension.uppercased() == "RAF" }.prefix(count)
        let nefs = files.filter { $0.pathExtension.uppercased() == "NEF" }.prefix(max(1, count / 3))
        let picked = Array(rafs) + Array(nefs)
        guard !picked.isEmpty else { throw XCTSkip("No RAWs in \(folder).") }

        let store = MemoryStore()
        let library = try KeepersLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("catalog"),
                                         device: DeviceID(name: "Mac"))
        var keys: [String] = []
        for url in picked {
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            let key = "\(url.lastPathComponent)-\(size)"
            _ = try await library.keep(KeepRequest(key: key, name: url.deletingPathExtension().lastPathComponent,
                                                   captureDate: nil, original: url, kind: .cameraRAW(url),
                                                   settings: EditSettings(), variantName: "Main"))
            keys.append(key)
        }
        func targets() async -> [(key: String, variant: Variant)] {
            var out: [(key: String, variant: Variant)] = []
            for key in keys { if let v = await library.mainVariant(of: key) { out.append((key, v)) } }
            return out
        }
        let original: @Sendable (String) async throws -> URL = { key in
            guard let url = await library.originalURL(of: key) else { throw LibraryOriginalError.originalMissing }
            return url
        }

        var report = ["PASTE SPIKE, \(picked.count) photos (\(rafs.count) RAF, \(nefs.count) NEF), VisionGate \(VisionGate.limit)"]
        func pass(_ name: String) async throws -> [String: PasteReading.Read] {
            let t0 = Date()
            let results = await PasteReading.readAll(await targets(), library: library, auto: true, original: original)
            let wall = Date().timeIntervalSince(t0)
            var reads: [String: PasteReading.Read] = [:]
            XCTAssertEqual(results.count, keys.count)
            for (key, result) in zip(keys, results) { reads[key] = try result.get() }
            let each = keys.map { String(format: "%@ %.1f", String($0.prefix(12)), reads[$0]!.seconds) }
            report.append(String(format: "%@: %.1f s in all, %.1f s a photo — %@", name, wall, wall / Double(keys.count),
                                 each.joined(separator: ", ")))
            return reads
        }

        let cold = try await pass("1. new keepers (masks measured, then Auto)")
        for key in keys {
            XCTAssertNotNil(cold[key]?.newAuto, "Auto ran on \(key)")
            XCTAssertNotNil(cold[key]?.target.regions, "regions read from the masks")
        }
        let warm = try await pass("2. masks saved, no baseline (Auto alone)")
        for key in keys { XCTAssertEqual(warm[key]?.newAuto, cold[key]?.newAuto, "the same Auto from the saved masks") }

        for (key, v) in await targets() {
            try await library.updateVariant(v.id, of: key, auto: .some(warm[key]?.newAuto), flush: false)
        }
        let based = try await pass("3. baseline there (no Auto)")
        for key in keys {
            XCTAssertNil(based[key]?.newAuto)
            XCTAssertEqual(based[key]?.target.auto, warm[key]?.newAuto)
            XCTAssertEqual(based[key]?.target.regions, cold[key]?.target.regions, "regions from the record, as from the masks")
        }
        print(report.joined(separator: "\n"))
    }
}
