import Foundation
import XCTest
@testable import LightsmithKit

/// The owner's own Lightsmith edits, as ground truth for Auto (`docs/AUTO-PLAN.md`, Testing).
///
/// Beside a RAF in `samples/` (or `samples/edits/`), either:
/// - `<name>.AAE`: the sidecar Photos writes when the original is exported with its edit
///   (Photos on the Mac: File › Export › Export Unmodified Original; on the phone: Share › Save
///   to Files with Options › All Photos Data). A property list holding the adjustment data.
/// - `<name>.json`: the edit's `EditSettings` JSON as is.
///
/// Only edits made on the film engine count (`EditSettings.decodeFilmEdit`: earlier ones open
/// on Standard but weren't made on it), and only if they change something Auto sets.
/// Developer › Export edits for Auto in the app writes the JSON for every Neutral edit in the
/// Lightsmith Library (`LibrarySession.exportEdits`). Older samples have the AAE instead, from when
/// edits were kept in Photos.
enum AutoReference {
    /// The owner's edit of `raf`, if a sidecar is there and holds a Lightsmith edit.
    static func edit(for raf: URL) -> EditSettings? {
        let folder = raf.deletingLastPathComponent()
        let stem = raf.deletingPathExtension().lastPathComponent.lowercased()
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return nil
        }
        let mine = files.filter { $0.deletingPathExtension().lastPathComponent.lowercased() == stem }
        func file(_ ext: String) -> Data? {
            mine.first { $0.pathExtension.lowercased() == ext }.flatMap { try? Data(contentsOf: $0) }
        }
        guard let s = file("aae").flatMap(settings(fromAAE:)) ?? file("json").flatMap(EditSettings.decodeFilmEdit),
              AutoAdjust.Values(s) != AutoAdjust.Values() else { return nil }
        return s
    }

    /// Settings from an AAE sidecar, nil when it isn't a Lightsmith edit.
    static func settings(fromAAE data: Data) -> EditSettings? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["adjustmentFormatIdentifier"] as? String == EditSettings.photosFormat.identifier,
              plist["adjustmentFormatVersion"] as? String == EditSettings.photosFormat.version,
              let adjustment = plist["adjustmentData"] as? Data else { return nil }
        return EditSettings.decodeFilmEdit(adjustment)
    }

    /// `s` escaped for HTML text and attributes.
    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// A contact-sheet page: `body` under `title`, rows of `<section>`s with `.strip`s of
    /// `<figure>`s, and `.meta` and `.note` lines, light or dark.
    static func page(title: String, body: String) -> String {
        """
        <!doctype html><html><head><meta charset=utf-8><meta name=viewport content="width=device-width, initial-scale=1">
        <title>\(esc(title))</title><style>
        :root { color-scheme: light dark; --bg: #fff; --fg: #111; --muted: #666; }
        @media (prefers-color-scheme: dark) { :root { --bg: #111; --fg: #eee; --muted: #999; } }
        body { background: var(--bg); color: var(--fg); font: 14px -apple-system, system-ui, sans-serif; margin: 16px; }
        h2 { font-size: 16px; margin: 24px 0 8px; }
        .strip { display: flex; gap: 8px; overflow-x: auto; }
        figure { margin: 0; flex: 0 0 auto; }
        img { height: 260px; display: block; }
        figcaption, .meta, .note { color: var(--muted); font-size: 12px; margin: 4px 0; }
        </style></head><body><h1>\(esc(title))</h1>\(body)</body></html>
        """
    }

    /// A data dump's file in `build/auto-data/` (kept apart from the contact sheets, which
    /// `AutoSheetTests` clears on every run), the folder made if needed.
    static func dataFile(_ name: String) throws -> URL {
        let folder = FilmPathProbeTests.repoRoot.appendingPathComponent("build/auto-data", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(name)
    }

    /// `body` on each of `urls`, several photos at once; the results in the order of `urls`. The
    /// first error (in that order) is rethrown. For the per-photo loops of the Auto tests.
    static func eachPhoto<T>(_ urls: [URL], _ body: (URL) throws -> T) throws -> [T] {
        let results = PhotoResults<T>(urls.count)
        DispatchQueue.concurrentPerform(iterations: urls.count) { i in
            let r = Result { try body(urls[i]) }
            results.lock.withLock { results.items[i] = r }
        }
        return try results.items.map { try $0!.get() }
    }

    private final class PhotoResults<T>: @unchecked Sendable {
        let lock = NSLock()
        var items: [Result<T, Error>?]
        init(_ n: Int) { items = Array(repeating: nil, count: n) }
    }

    /// RAWs to sheet: `samples/*.RAF` and `samples/edits/` (RAFs and merged DNGs; with
    /// LIGHTSMITH_SAMPLES=1), plus LIGHTSMITH_TEST_RAF.
    static var rafs: [URL] {
        let edits = ProcessInfo.processInfo.environment["LIGHTSMITH_SAMPLES"] == "1" ? FilmPathProbeTests.rafs(in: "samples/edits", extensions: ["RAF", "DNG"]) : []
        return FilmPathProbeTests.rafs + edits
    }

    /// RAFs and DNGs anywhere under LIGHTSMITH_RAF_DIR (not in `edits-excluded` or a backup),
    /// only those named in LIGHTSMITH_ONLY when it's set; skips the test without the folder.
    static func rafsUnderFolder() throws -> [URL] {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["LIGHTSMITH_RAF_DIR"] else { throw XCTSkip("Set LIGHTSMITH_RAF_DIR.") }
        let names = env["LIGHTSMITH_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        return (FileManager.default.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)?.allObjects ?? [])
            .compactMap { $0 as? URL }
            .filter { ["RAF", "DNG"].contains($0.pathExtension.uppercased()) }
            .filter { !$0.path.contains("excluded") && !$0.path.contains("backup") }
            .filter { names?.contains($0.deletingPathExtension().lastPathComponent) ?? true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The photos a data test reads: `selectedRAFs`, and those under LIGHTSMITH_RAF_DIR when it's
    /// set, each path once; skips the test without any.
    /// Each sample's newest edit (any Lightsmith edit, Neutral or not) in `samples/edits` and
    /// `samples/auto-export-*`, by name: the newest export's wins.
    static func newestEdits() throws -> [String: (raf: URL, edit: EditSettings)] {
        let folders = (try FileManager.default.contentsOfDirectory(atPath: FilmPathProbeTests.repoRoot.appendingPathComponent("samples").path))
            .filter { $0.hasPrefix("auto-export-") }.sorted().map { "samples/" + $0 }
        var photos: [String: (raf: URL, edit: EditSettings)] = [:]
        for folder in ["samples/edits"] + folders {
            for raf in FilmPathProbeTests.rafs(in: folder) {
                let json = raf.deletingPathExtension().appendingPathExtension("json")
                guard let data = try? Data(contentsOf: json), let edit = EditSettings.decode(data) else { continue }
                photos[raf.deletingPathExtension().lastPathComponent] = (raf, edit)
            }
        }
        return photos
    }

    static func dataRAFs() throws -> [URL] {
        var urls = selectedRAFs
        if ProcessInfo.processInfo.environment["LIGHTSMITH_RAF_DIR"] != nil { urls += try rafsUnderFolder() }
        var seen = Set<String>()
        urls = urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1, LIGHTSMITH_TEST_RAF or LIGHTSMITH_RAF_DIR.") }
        return urls
    }

    /// `rafs`, only those named in LIGHTSMITH_ONLY (comma-separated, no extension) when it's set.
    static var selectedRAFs: [URL] {
        guard let only = ProcessInfo.processInfo.environment["LIGHTSMITH_ONLY"] else { return rafs }
        let names = Set(only.split(separator: ",").map(String.init))
        return rafs.filter { names.contains($0.deletingPathExtension().lastPathComponent) }
    }

    /// How far `values` are from the owner's, per value: exposure in EV (on top of the frame's
    /// starting exposure, so an edit re-based elsewhere still compares), temperature in mireds,
    /// tint in units, the sliders ×100.
    /// White balance `kelvin` as mireds warmer than as shot (nil: as shot).
    static func warmth(_ kelvin: Double?, source: EditRenderer.Source) -> Double {
        kelvin.map(source.miredOffset(of:)) ?? 0
    }

    /// `tint` less the as-shot tint (nil: as shot).
    static func tintShift(_ tint: Double?, source: EditRenderer.Source) -> Double {
        tint.map { $0 - source.asShotTint } ?? 0
    }

    /// The owner's edits on Neutral all carry +6 Vibrance for Neutral's lack of colour; Auto no
    /// longer adds it (new edits open on Classic, which has its own: Dec 2), so it isn't an error.
    static func neutralVibrance(_ owner: EditSettings) -> Double {
        owner.stock == StockLibrary.standardID ? 0.06 : 0
    }

    static func errors(_ values: AutoAdjust.Values, of auto: EditSettings, against owner: EditSettings,
                       source: EditRenderer.Source) -> [String: Double] {
        return [
            "exposure": abs((auto.baseExposure + values.exposure) - (owner.baseExposure + owner.exposure)),
            "temperature": abs(warmth(values.temperature, source: source) - warmth(owner.temperature, source: source)),
            "tint": abs(tintShift(values.tint, source: source) - tintShift(owner.tint, source: source)),
            "highlights": abs(values.highlights - owner.highlights) * 100,
            "shadows": abs(values.shadows - owner.shadows) * 100,
            "vibrance": abs(values.vibrance - (owner.vibrance - neutralVibrance(owner))) * 100,
        ]
    }
}
