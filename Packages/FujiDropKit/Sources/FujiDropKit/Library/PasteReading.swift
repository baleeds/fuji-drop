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
    public static func read(_ variant: Variant, of key: String, raw: URL, library: LightsmithLibrary, auto: Bool,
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
    public static func readAll(_ targets: [(key: String, variant: Variant)], library: LightsmithLibrary, auto: Bool,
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

    /// `variant` as copied (⌘C): the settings it opens with on its original `raw`, its baseline,
    /// the original's as shot and size. Nothing measured.
    public static func copy(_ variant: Variant, of key: String, raw: URL, library: LightsmithLibrary,
                            camera: String?) async throws -> CopiedEdit {
        let target = try await read(variant, of: key, raw: raw, library: library, auto: false, regions: false).target
        return CopiedEdit(settings: target.settings, auto: target.auto, asShot: target.asShot, size: target.size, camera: camera)
    }

    /// Where a paste has got to: targets read so far, of how many, and how many Auto runs on
    /// first (no baseline yet).
    public struct Progress: Sendable {
        public var done: Int
        public var total: Int
        public var autoFirst: Int
    }

    /// What a paste did: its `BatchEdit` (for undo), and the keepers it couldn't paste onto,
    /// with why.
    public struct Outcome: Sendable {
        public var edit: BatchEdit
        public var failures: [(key: String, reason: String)]
    }
}

extension LightsmithLibrary {
    /// Pastes `copied` onto each of `refs` with `choices` (docs/PRESETS-PLAN.md, B4): each
    /// variant read (`PasteReading.readAll`, Auto run first where an Auto-based group needs a
    /// baseline it hasn't got), the edit worked out (`CopiedEdit.applied`), then all written
    /// in one go (`apply`). Onto a new variant when `choices.newVariant`, which starts with the
    /// photo's baseline; the main one keeps its own unless Auto made one for the paste. One
    /// keeper failing doesn't stop the rest. A paste and a preset both go through here.
    public func paste(_ copied: CopiedEdit, choices: PasteChoices, onto refs: [VariantRef],
                      original: @escaping @Sendable (String) async throws -> URL,
                      progress: @escaping @Sendable (PasteReading.Progress) -> Void = { _ in }) async -> PasteReading.Outcome {
        let auto = copied.needsTargetAuto(choices)
        var (targets, failures) = editable(refs)
        let autoFirst = auto ? targets.filter { $0.variant.auto == nil }.count : 0
        progress(.init(done: 0, total: targets.count, autoFirst: autoFirst))
        let reads = await PasteReading.readAll(targets, library: self, auto: auto, regions: copied.needsTargetRegions(choices),
                                               original: original) { done, total in
            progress(.init(done: done, total: total, autoFirst: autoFirst))
        }
        var changes: [VariantChange] = []
        for ((key, v), result) in zip(targets, reads) {
            do {
                let read = try result.get()
                let settings = try copied.applied(onto: read.target, choices: choices)
                changes.append(VariantChange(key: key, variant: choices.newVariant ? nil : v.id, settings: settings,
                                             auto: choices.newVariant ? .some(read.target.auto) : read.newAuto.map { .some($0) },
                                             expected: .init(v)))
            } catch is CancellationError {
                failures.append((key, "stopped"))
            } catch {
                failures.append((key, error.localizedDescription))
            }
        }
        // Stopped before these were read.
        failures += targets.dropFirst(reads.count).map { ($0.key, "stopped") }
        let edit = await apply(changes)
        return .init(edit: edit, failures: failures + edit.skipped)
    }

    /// Sets each of `refs` to its own Auto, as the editor's Auto button does: Auto run afresh
    /// from the variant's settings (a stored baseline isn't reused), and its result both the
    /// settings and the new baseline. Written in one go, for one undo, as a paste is.
    public func applyAuto(onto refs: [VariantRef], original: @escaping @Sendable (String) async throws -> URL,
                          progress: @escaping @Sendable (PasteReading.Progress) -> Void = { _ in }) async -> PasteReading.Outcome {
        var (targets, failures) = editable(refs)
        progress(.init(done: 0, total: targets.count, autoFirst: 0))
        // Read as having no baseline, so Auto runs on every one.
        let fresh = targets.map { target -> (key: String, variant: Variant) in
            var v = target.variant
            v.auto = nil
            return (target.key, v)
        }
        let reads = await PasteReading.readAll(fresh, library: self, auto: true, regions: false, original: original) { done, total in
            progress(.init(done: done, total: total, autoFirst: 0))
        }
        var changes: [VariantChange] = []
        for ((key, v), result) in zip(targets, reads) {
            do {
                guard let auto = try result.get().newAuto else { continue }
                changes.append(VariantChange(key: key, variant: v.id, settings: auto, auto: .some(auto), expected: .init(v)))
            } catch is CancellationError {
                failures.append((key, "stopped"))
            } catch {
                failures.append((key, error.localizedDescription))
            }
        }
        failures += targets.dropFirst(reads.count).map { ($0.key, "stopped") }
        let edit = await apply(changes)
        return .init(edit: edit, failures: failures + edit.skipped)
    }

    /// The variants of `refs` a paste can change, and why each of the others can't be.
    private func editable(_ refs: [VariantRef]) -> (targets: [(key: String, variant: Variant)],
                                                    failures: [(key: String, reason: String)]) {
        var failures: [(key: String, reason: String)] = []
        var targets: [(key: String, variant: Variant)] = []
        for ref in refs {
            guard let v = variant(ref.id, of: ref.key), !v.deleted else {
                failures.append((ref.key, "not in the library any more"))
                continue
            }
            guard !v.isReadOnly else {
                failures.append((ref.key, "edited in a newer version of Lightsmith"))
                continue
            }
            targets.append((ref.key, v))
        }
        return (targets, failures)
    }
}
