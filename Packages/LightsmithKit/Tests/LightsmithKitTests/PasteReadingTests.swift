@testable import LightsmithKit
import XCTest

/// Targets read for a paste outside the editor (docs/PRESETS-PLAN.md, B3), and the spike:
/// seconds per photo on this Mac. On sample RAWs: `LIGHTSMITH_RAF_DIR` names a folder of them
/// (`PASTE_COUNT` how many, default 6). Run optimised:
/// `LIGHTSMITH_RAF_DIR=~/code/fuji-drop/samples tools/auto-tests.sh PasteReadingTests`.
final class PasteReadingTests: XCTestCase {
    var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("PasteReadingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    /// The Mac's ⌘C then the sheet's Paste, on two sample keepers: an edited photo with no
    /// Auto baseline copied from the library, pasted with the default choices (every group
    /// Fixed, as there's no Auto to compare with) onto an unedited one.
    func testACopiedEditWithNoBaselinePastesItsValues() async throws {
        let folder = (("~/code/fuji-drop/samples") as NSString).expandingTildeInPath
        let files = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.uppercased() == "RAF" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard files.count >= 2 else { throw XCTSkip("Needs two RAFs in \(folder).") }
        let library = try LightsmithLibrary(store: MemoryStore().device(), catalogDirectory: temp.appendingPathComponent("catalog"),
                                         device: DeviceID(name: "Mac"))
        var keys: [String] = []
        for url in files.prefix(2) {
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            let key = "\(url.lastPathComponent)-\(size)"
            _ = try await library.keep(KeepRequest(key: key, name: url.deletingPathExtension().lastPathComponent,
                                                   captureDate: nil, original: url, kind: .cameraRAW(url),
                                                   settings: EditSettings(), variantName: "Main"))
            keys.append(key)
        }
        let sourceVariant = await library.mainVariant(of: keys[0])
        var edited = try XCTUnwrap(sourceVariant).settings
        edited.exposure = 0.7
        edited.shadows = 0.3
        edited.vibrance = 0.25
        try await library.updateVariant(try XCTUnwrap(sourceVariant).id, of: keys[0], settings: edited, flush: false)

        let sourceNow = await library.mainVariant(of: keys[0]), rawURL = await library.originalURL(of: keys[0])
        let source = try XCTUnwrap(sourceNow), raw = try XCTUnwrap(rawURL)
        let copied = try await PasteReading.copy(source, of: keys[0], raw: raw, library: library, camera: "X-T1")
        XCTAssertNil(copied.auto)
        XCTAssertEqual(copied.settings.exposure, 0.7, accuracy: 1e-9)

        let targetNow = await library.mainVariant(of: keys[1])
        let target = try XCTUnwrap(targetNow)
        let original: @Sendable (String) async throws -> URL = { key in
            guard let url = await library.originalURL(of: key) else { throw LibraryOriginalError.originalMissing }
            return url
        }
        let outcome = await library.paste(copied, choices: .defaults, onto: [VariantRef(key: keys[1], id: target.id)],
                                          original: original)
        XCTAssertTrue(outcome.failures.isEmpty, "\(outcome.failures)")
        XCTAssertEqual(outcome.edit.writes.count, 1)
        let pastedNow = await library.mainVariant(of: keys[1])
        let pasted = try XCTUnwrap(pastedNow)
        XCTAssertEqual(pasted.settings.exposure, 0.7, accuracy: 1e-9)
        XCTAssertEqual(pasted.settings.vibrance, 0.25, accuracy: 1e-9)
    }

    /// Apply Auto on two sample keepers, one edited: each is set to its own Auto (settings and
    /// baseline alike), in one undo.
    func testApplyAutoSetsEachToItsOwnAuto() async throws {
        let folder = (("~/code/fuji-drop/samples") as NSString).expandingTildeInPath
        let files = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.uppercased() == "RAF" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard files.count >= 2 else { throw XCTSkip("Needs two RAFs in \(folder).") }
        let library = try LightsmithLibrary(store: MemoryStore().device(), catalogDirectory: temp.appendingPathComponent("catalog"),
                                         device: DeviceID(name: "Mac"))
        var refs: [VariantRef] = []
        for url in files.prefix(2) {
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            let key = "\(url.lastPathComponent)-\(size)"
            _ = try await library.keep(KeepRequest(key: key, name: url.deletingPathExtension().lastPathComponent,
                                                   captureDate: nil, original: url, kind: .cameraRAW(url),
                                                   settings: EditSettings(), variantName: "Main"))
            let v = await library.mainVariant(of: key)
            refs.append(VariantRef(key: key, id: try XCTUnwrap(v).id))
        }
        var edited = EditSettings()
        edited.exposure = 2
        try await library.updateVariant(refs[0].id, of: refs[0].key, settings: edited, flush: false)
        let original: @Sendable (String) async throws -> URL = { key in
            guard let url = await library.originalURL(of: key) else { throw LibraryOriginalError.originalMissing }
            return url
        }

        let outcome = await library.applyAuto(onto: refs, original: original)
        XCTAssertTrue(outcome.failures.isEmpty, "\(outcome.failures)")
        XCTAssertEqual(outcome.edit.writes.count, 2)
        for ref in refs {
            let now = await library.variant(ref.id, of: ref.key)
            let v = try XCTUnwrap(now)
            XCTAssertNotNil(v.auto)
            XCTAssertEqual(v.settings, v.auto, "its own Auto, saved as its baseline")
        }
        let first = await library.variant(refs[0].id, of: refs[0].key)
        XCTAssertNotEqual(try XCTUnwrap(first).settings.exposure, 2, "Auto set the exposure")

        let left = await library.undo(outcome.edit)
        XCTAssertTrue(left.isEmpty)
        let back = await library.variant(refs[0].id, of: refs[0].key)
        XCTAssertEqual(try XCTUnwrap(back).settings.exposure, 2)
        XCTAssertNil(try XCTUnwrap(back).auto)
    }

    /// Three passes over the same keepers, as a paste meets them:
    /// 1. new keepers: masks measured and saved, then Auto;
    /// 2. masks saved, no baseline (opened before, Auto never run): Auto alone;
    /// 3. a baseline already there: nothing runs but the header and the saved masks.
    func testSpikeSecondsPerPhoto() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["LIGHTSMITH_RAF_DIR"] else { throw XCTSkip("Set LIGHTSMITH_RAF_DIR to a folder of RAWs.") }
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
        let library = try LightsmithLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("catalog"),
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
        // The whole paste (`LightsmithLibrary.paste`): Light on Auto from the first photo onto the rest.
        let firstVariant = await library.mainVariant(of: keys[0])
        let first = try XCTUnwrap(firstVariant)
        var source = try XCTUnwrap(first.auto)
        source.exposure += 0.3
        let copied = CopiedEdit(settings: source, auto: first.auto)
        var choices = PasteChoices.defaults
        choices[.light] = .auto
        let rest = await targets().dropFirst().map { VariantRef(key: $0.key, id: $0.variant.id) }
        let t0 = Date()
        let outcome = await library.paste(copied, choices: choices, onto: rest, original: original)
        report.append(String(format: "4. paste, Light on Auto, onto %d: %.1f s", rest.count, Date().timeIntervalSince(t0)))
        XCTAssertTrue(outcome.failures.isEmpty, "\(outcome.failures)")
        XCTAssertEqual(outcome.edit.writes.count, rest.count)
        for ref in rest {
            let pasted = await library.variant(ref.id, of: ref.key)
            let v = try XCTUnwrap(pasted)
            let auto = try XCTUnwrap(v.auto)
            XCTAssertEqual(v.settings.exposure, min(max(auto.exposure + 0.3, -3), 3), accuracy: 1e-9, "its Auto plus the offset")
        }
        print(report.joined(separator: "\n"))
    }
}
