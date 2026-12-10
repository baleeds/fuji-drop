import Foundation

/// The editors' fills of removals (docs/REMOVE-PLAN.md), one at a time, for both apps: a new
/// one's (what's marked), Fill Again's, and those filled again because noise reduction changed
/// (the fill keeps the noise it was made with). The fill and the pixels it starts from are worked
/// off the main thread; each is timed in `log`. What a fill's patch does to the edit, and where
/// its files are saved, stay with the editor.
@MainActor
public final class RemovalFills {
    public enum Why: String, Sendable {
        case new, again
        case noise = "for noise reduction"
    }

    /// A fill made: its files and patch, and for a new removal, its area's file (with its PNG to
    /// save, when it's new: the object and the brush together).
    public struct Filled: Sendable {
        public var made: RemovalFill.Made
        public var area: (file: MaskFile, png: Data?)?
    }

    /// The removal being filled (a new one: its draft's id); nil when none is.
    public private(set) var filling: UUID? {
        willSet { if filling != newValue { willChange() } }
    }
    /// Called before `filling` changes (the editor's `objectWillChange`).
    public var willChange: () -> Void = {}
    /// Called when a fill ends, either way: the editor looks for the next stale one.
    public var ended: () -> Void = {}
    /// A line for each fill (render.log on the phone, the editor's log on the Mac).
    public var log: (String) -> Void = { _ in }

    /// Removals whose filling again for noise reduction failed: not tried again until noise
    /// reduction changes again.
    private var failed: Set<UUID> = []
    /// Bumped by `reset`: a fill from before it is dropped.
    private var generation = 0

    public init() {}

    /// Noise reduction changed: those that failed are tried again.
    public func noiseChanged() { failed = [] }

    /// Another photo, or the editor closed: what's under way is dropped when it ends.
    public func reset() {
        generation += 1
        filling = nil
        failed = []
    }

    /// The first removal filled at noise reduction other than the edit's, not failed since it
    /// changed; nil while a fill's under way.
    public func stale(in settings: EditSettings) -> Removal? {
        guard filling == nil else { return nil }
        return settings.removals.first { $0.needsFillAgain(noise: settings.noise) && !failed.contains($0.id) }
    }

    /// Fills what's marked in `draft` over `source` as `settings` has it (all its removals in).
    public func fillNew(_ draft: RemovalDraft, source: EditRenderer.Source, settings: EditSettings,
                        done: @escaping (Filled) -> Void, failed: @escaping (Error) -> Void) {
        run(draft.id, .new, done: done, failed: failed) {
            guard let area = draft.area() else { throw RemovalFill.FillError.areaMissing }
            return Filled(made: try RemovalFill.fill(source, settings: settings, area: area.plane), area: (area.file, area.png))
        }
    }

    /// Fills `removal`'s area again over `source` as `settings` has it (the removals before it in).
    public func fillAgain(_ removal: Removal, _ why: Why, source: EditRenderer.Source, settings: EditSettings,
                          done: @escaping (Filled) -> Void, failed: @escaping (Error) -> Void) {
        run(removal.id, why, done: done, failed: failed) {
            guard let plane = removal.areaPlane else { throw RemovalFill.FillError.areaMissing }
            return Filled(made: try RemovalFill.fill(source, settings: settings, area: plane, before: removal.id), area: nil)
        }
    }

    private func run(_ id: UUID, _ why: Why, done: @escaping (Filled) -> Void, failed onFailure: @escaping (Error) -> Void,
                     _ make: @escaping @Sendable () throws -> Filled) {
        guard filling == nil else { return }
        filling = id
        let generation = self.generation, started = Date()
        Task { [weak self] in
            let result = await Background.editor { Result { try make() } }
            guard let self, generation == self.generation else { return }
            let seconds = Date().timeIntervalSince(started)
            filling = nil
            switch result {
            case .success(let filled):
                log(String(format: "removal filled (%@) in %.2f s, crop %d px, EXR %d KB", why.rawValue, seconds,
                           filled.made.patch.side, filled.made.exr.count / 1024))
                done(filled)
            case .failure(let error):
                if why == .noise { failed.insert(id) }
                log(String(format: "removal fill (%@) failed after %.2f s: %@", why.rawValue, seconds, "\(error)"))
                onFailure(error)
            }
            ended()
        }
    }
}

extension EditSettings {
    /// The removal `id` shown, or kept but not rendered.
    public mutating func toggleRemovalShown(id: UUID) {
        if let i = removals.firstIndex(where: { $0.id == id }) { removals[i].shown.toggle() }
    }

    public mutating func deleteRemoval(id: UUID) {
        removals.removeAll { $0.id == id }
    }

    /// The removal `id`'s fill replaced.
    public mutating func setRemovalPatch(_ patch: RemovalPatch, id: UUID) {
        if let i = removals.firstIndex(where: { $0.id == id }) { removals[i].patch = patch }
    }
}

extension Removal.Kind {
    /// Its name in the editors' lists.
    public var title: String {
        switch self {
        case .object: return "Object"
        case .brushed: return "Brushed"
        }
    }

    public var systemImage: String {
        switch self {
        case .object: return "wand.and.rays"
        case .brushed: return "paintbrush.pointed"
        }
    }
}
