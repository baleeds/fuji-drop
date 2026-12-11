import CoreGraphics
import Foundation

/// A keeper's variant read for a paste or a preset, outside the editor (docs/PRESETS-PLAN.md,
/// B3): what `CopiedEdit.applied(onto:choices:)` needs of it, with Auto run first when the
/// paste needs a baseline it doesn't have. The editor's steps: the original's header, the
/// settings it would open with, the keeper's saved masks (measured and saved when it has none
/// and Auto needs them), Auto's scene and solve, then its region recipe.
public enum PasteReading {
    /// One target as read.
    public struct Read: Sendable {
        public var target: PasteTarget
        /// The baseline Auto made here, to save with the paste (nil: it had one, or none was
        /// needed).
        public var newAuto: EditSettings?
        public var seconds: Double
    }

    /// Reads `variant` of `key` from its original `raw`. `auto`: run Auto when the variant has
    /// no baseline. `regions`: find which regions and faces it has (from its saved record, else
    /// its masks measured and saved; nil for a paste that touches neither). `saving`: masks
    /// measured here are saved with the keeper (not for a variant from a newer app). Blocking
    /// work runs on the background queues; Vision requests go through `VisionGate` as
    /// everywhere.
    public static func read(_ variant: Variant, of key: String, raw: URL, library: KeepersLibrary, auto: Bool,
                            regions: Bool = true, saving: Bool = true,
                            progress: AutoAdjust.Progress? = nil) async throws -> Read {
        let t0 = Date()
        let (source, start) = try await Background.decode {
            Result { () throws -> (EditRenderer.Source, EditSettings) in
                let source = try EditRenderer.Source(url: raw)
                return (source, variant.opening(on: source).0)
            }
        }.get()
        let runAuto = auto && variant.auto == nil
        // Auto needs the masks. A paste without it needs only which regions and faces are
        // there: from the keeper's saved record (one small file, no mask read), else measured.
        let record = runAuto || !regions ? nil : await library.savedMeasurements(of: key)
        var newAuto: EditSettings?, found: (regions: Set<MaskRegion>, faces: Bool)?
        if let record {
            found = (record.regions, record.hasFaces)
        } else if runAuto || regions {
            let reading = PhotoReading(source, baseExposure: start.baseExposure)
            let masks = try await library.editorMasks(of: key, reading: reading, saving: saving,
                                                      versions: start.maskVersions, background: true)
            found = (masks.regions, masks.hasFaces)
            if runAuto {
                newAuto = try await Background.decode {
                    Result { () throws -> EditSettings in
                        progress?("Analyzing…")
                        return try reading.solveAuto(from: start, progress: progress).withRegions(masks, progress: progress).settings
                    }
                }.get()
            }
        }
        let target = PasteTarget(settings: start, auto: newAuto ?? variant.auto,
                                 asShot: .init(kelvin: source.asShotTemperature, tint: source.asShotTint),
                                 size: source.size, regions: found?.regions, hasFaces: found?.faces)
        return Read(target: target, newAuto: newAuto, seconds: Date().timeIntervalSince(t0))
    }

    /// Reads every target in turn, the next few originals downloading meanwhile (`original`:
    /// the keeper's original as a file, fetched if need be), `auto` and `regions` as in `read`.
    /// Returns a result per target, in order; one that can't be read doesn't stop the rest.
    /// `progress` hears how many are done after each. Cancelled, it stops at once, the
    /// downloads with it; the targets not reached are left out.
    public static func readAll(_ targets: [(key: String, variant: Variant)], library: KeepersLibrary, auto: Bool,
                               regions: Bool = true, ahead: Int = 3,
                               original: @escaping @Sendable (String) async throws -> URL,
                               progress: @escaping @Sendable (_ done: Int, _ total: Int) -> Void = { _, _ in })
        async -> [Result<Read, Error>] {
        var downloads: [Int: Task<URL, Error>] = [:]
        defer { downloads.values.forEach { $0.cancel() } }
        var out: [Result<Read, Error>] = []
        for (i, (key, variant)) in targets.enumerated() {
            guard !Task.isCancelled else { break }
            for j in i..<min(i + ahead + 1, targets.count) where downloads[j] == nil {
                let key = targets[j].key
                downloads[j] = Task { try await original(key) }
            }
            let download = downloads.removeValue(forKey: i)!
            do {
                let raw = try await withTaskCancellationHandler { try await download.value } onCancel: { download.cancel() }
                out.append(.success(try await read(variant, of: key, raw: raw, library: library, auto: auto,
                                                   regions: regions, saving: !variant.isReadOnly)))
            } catch {
                out.append(.failure(error))
            }
            progress(i + 1, targets.count)
        }
        return out
    }
}
