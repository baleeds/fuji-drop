import Foundation

/// One photo's part of a change to many (a paste, a preset): the variant's new recipe and,
/// when Auto ran for it, its new baseline.
public struct VariantChange: Sendable {
    public var key: String
    /// The variant changed; nil makes a new one (named `name`, else after its look).
    public var variant: UUID?
    public var name: String?
    public var settings: EditSettings
    /// The Auto baseline: nil leaves it as it is, `.some(nil)` clears it.
    public var auto: EditSettings??
    /// The variant as the change was worked out from: if it's changed since (in the editor, on
    /// another device), the change is skipped rather than overwrite that edit.
    public var expected: BatchEdit.Recipe?

    public init(key: String, variant: UUID?, name: String? = nil, settings: EditSettings, auto: EditSettings?? = nil,
                expected: BatchEdit.Recipe? = nil) {
        (self.key, self.variant, self.name, self.settings, self.auto) = (key, variant, name, settings, auto)
        self.expected = expected
    }
}

/// What a change to many photos did, for undoing it in one go (`LightsmithLibrary.undo`).
public struct BatchEdit: Sendable {
    /// A variant's recipe and Auto baseline.
    public struct Recipe: Equatable, Sendable {
        public var settings: EditSettings
        public var auto: EditSettings?

        public init(_ variant: Variant) { (settings, auto) = (variant.settings, variant.auto) }
    }

    /// A variant the change wrote: as it was (nil: the change made it) and as it left it.
    public struct Write: Sendable {
        public var ref: VariantRef
        public var before: Recipe?
        public var after: Recipe
    }

    /// A preset the change rewrote (`updateToLatestVersion`): its edit before and after.
    public struct PresetWrite: Sendable {
        public var id: UUID
        public var before: CopiedEdit
        public var after: CopiedEdit
    }

    public var writes: [Write] = []
    public var presetWrites: [PresetWrite] = []
    /// Photos (or presets, by name) it couldn't change (gone, or a variant from a newer app), and why.
    public var skipped: [(key: String, reason: String)] = []
}

extension LightsmithLibrary {
    /// Writes each change (one photo failing doesn't stop the rest), then sends them all in
    /// one flush. A change that leaves a variant as it was isn't counted.
    public func apply(_ changes: [VariantChange]) async -> BatchEdit {
        var edit = BatchEdit()
        for change in changes {
            do {
                let written: Variant, before: Variant?
                if let id = change.variant {
                    before = variant(id, of: change.key)
                    if let expected = change.expected, let before, BatchEdit.Recipe(before) != expected {
                        edit.skipped.append((change.key, "changed while pasting"))
                        continue
                    }
                    written = try await updateVariant(id, of: change.key, settings: change.settings,
                                                      auto: change.auto, flush: false)
                } else {
                    before = nil
                    written = try await createVariant(of: change.key,
                                                      name: change.name ?? defaultVariantName(for: change.settings, of: change.key),
                                                      settings: change.settings, auto: change.auto ?? nil, flush: false)
                }
                let write = BatchEdit.Write(ref: VariantRef(key: change.key, id: written.id),
                                            before: before.map(BatchEdit.Recipe.init), after: .init(written))
                if write.before != write.after { edit.writes.append(write) }
            } catch {
                edit.skipped.append((change.key, error.localizedDescription))
            }
        }
        await flushOutbox()
        return edit
    }

    /// Undoes `edit`: each variant it rewrote gets its recipe and baseline back, each one it
    /// made goes. A variant changed since (here or on another device), made main since, or
    /// (one it rewrote) deleted since, is left as it is, so undo never throws away a later
    /// edit. Returns those left.
    @discardableResult
    public func undo(_ edit: BatchEdit) async -> [VariantRef] {
        var left: [VariantRef] = []
        for write in edit.writes {
            let (key, id) = (write.ref.key, write.ref.id)
            // Gone since: nothing to undo for one the paste made; one it rewrote can't come back.
            guard let now = variant(id, of: key), !now.deleted else {
                if write.before != nil { left.append(write.ref) }
                continue
            }
            do {
                guard BatchEdit.Recipe(now) == write.after else { throw LibraryError.unknownVariant(id) }
                if let before = write.before {
                    try await updateVariant(id, of: key, settings: before.settings, auto: .some(before.auto), flush: false)
                } else {
                    guard mainVariant(of: key)?.id != id else { throw LibraryError.unknownVariant(id) }
                    try await deleteVariant(id, of: key, flush: false)
                }
            } catch {
                left.append(write.ref)
            }
        }
        // A preset changed or deleted since is left as it is.
        for write in edit.presetWrites {
            guard let now = preset(write.id), !now.deleted, !now.isReadOnly, now.edit == write.after else { continue }
            _ = try? await updatePreset(write.id, edit: write.before)
        }
        await flushOutbox()
        return left
    }
}
