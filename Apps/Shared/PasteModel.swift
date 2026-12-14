import LightsmithKit
import SwiftUI

/// The editor, as copy and paste see it: the photo open, its edit as it is this moment, and a
/// paste onto it taken in as one of its steps. Both apps' editors are one.
@MainActor
protocol PasteEditor: AnyObject {
    /// The photo open; nil while none is.
    var photo: VariantRef? { get }
    /// Saves what hasn't been saved yet.
    func saveNow() async
    /// The edit as it is this moment, as copied; nil before it has loaded.
    func copiedEdit(camera: String?) -> CopiedEdit?
    /// A paste (or its undo) wrote `settings` to the photo open: shown as one undoable step.
    func takeFromLibrary(settings: EditSettings, auto: EditSettings?)
}

/// Copy and paste of edits, and applying presets and Auto, on both apps (docs/PRESETS-PLAN.md,
/// B4, B6, B7). Copy reads an edit: the photo open in the editor as it is, else a variant from
/// the library (its original downloaded if need be). Choose What to Paste opens the sheet to
/// choose Off · Fixed · Auto per group first; Paste Edit pastes at once with the last choices.
/// The paste itself is the kit's (`LightsmithLibrary.paste`); here are the clip, the run with its
/// progress (`status`, the Mac's footer and the iPhone's banner) and one Undo for the whole
/// paste.
@MainActor
final class PasteModel: ObservableObject {
    /// What ⌘C copied, and from which photo.
    struct Clip {
        var edit: CopiedEdit
        /// The photo's name, or the preset's.
        var name: String
    }

    /// The sheet (⌘V): what it pastes, onto which targets.
    struct SheetRequest: Identifiable {
        let id = UUID()
        let clip: Clip
        let targets: [VariantRef]
        /// What the sheet opens with: the last choices pasted with.
        let choices: PasteChoices

        /// Why Auto isn't offered, when it isn't.
        var autoOffNote: String? {
            clip.edit.hasAuto ? nil : "Auto is off: \(clip.name) has no Auto to compare with, so those groups paste Fixed."
        }

        /// The warning when `cameras` (the targets') aren't all the clip's camera.
        func mixedCameraWarning(_ cameras: Set<String>) -> String? {
            guard clip.edit.mixesCameras(cameras) else { return nil }
            return "These photos aren't all from the camera \(clip.name) was taken with. Their base exposures differ, so Fixed Light lands differently on each; Auto Light avoids that."
        }
    }

    @Published private(set) var clip: Clip?
    @Published var sheet: SheetRequest?
    /// A copy that couldn't be done, shown once.
    @Published var failure: String?
    /// A paste or its undo under way.
    @Published private(set) var isRunning = false
    /// A ⌘C still reading its photo: ⌘V waits for it rather than paste the clip before.
    @Published private(set) var copying = false
    private var copies = 0
    /// The last paste and what it applied (`start`'s `applying`), until undone or replaced.
    @Published private var last: (edit: BatchEdit, applying: String?)?
    /// The footer's line: watched there alone, so each photo pasted redraws only the footer.
    let status = PasteStatus()
    private var worker: Task<Void, Never>?
    private var run = 0

    let session: LibrarySession
    /// The editor while one is open (the iPhone's comes and goes).
    weak var editor: PasteEditor?
    /// Where the choices Paste Edit pastes with are kept, on this device.
    let choicesKey: String

    init(session: LibrarySession, editor: PasteEditor? = nil, choicesKey: String) {
        self.session = session
        self.editor = editor
        self.choicesKey = choicesKey
    }

    var canUndo: Bool { last != nil && !isRunning }

    /// Whether ⌘V (or the sheet) can paste onto `targets` now.
    func canPaste(onto targets: [VariantRef]) -> Bool { clip != nil && !copying && !isRunning && !targets.isEmpty }

    // MARK: Copying

    /// ⌘C: `ref`'s edit (`PasteReading.copy`: its original downloaded if it isn't here). The
    /// photo open in the editor is copied from the editor, as it is this moment. A later ⌘C
    /// wins over one still reading.
    func copy(_ ref: VariantRef) {
        guard let library = session.library else { return }
        copies += 1
        let current = copies
        copying = true
        Task {
            defer { if copies == current { copying = false } }
            let item = await library.item(ref.key)
            let name = item?.name ?? ref.key
            if copies == current { status.copy = .reading(name) }
            do {
                let read = try await self.read(ref, library: library, item: item)
                guard copies == current else { return }
                if let read {
                    clip = read
                    status.copy = .copied(read.name, hasAuto: read.edit.hasAuto)
                } else {
                    // The last copy stays what pastes; the footer says so again.
                    status.copy = clip.map { .copied($0.name, hasAuto: $0.edit.hasAuto) }
                    failure = "Couldn't copy the edit of \(name): it isn't in the library any more."
                }
            } catch {
                guard copies == current else { return }
                status.copy = clip.map { .copied($0.name, hasAuto: $0.edit.hasAuto) }
                failure = "Couldn't copy the edit of \(name): \(error.localizedDescription)"
            }
        }
    }

    /// `ref`'s edit as copied: from the editor as it is this moment when it's the photo open,
    /// else from the library (its original downloaded if it isn't here). Nil when the photo or
    /// variant is gone. A new preset is made from this too. `item`: `ref`'s, if it's been looked up.
    func read(_ ref: VariantRef, library: LightsmithLibrary, item: LibraryPhotoItem? = nil) async throws -> Clip? {
        var item = item
        if item == nil { item = await library.item(ref.key) }
        guard let item else { return nil }
        let camera = item.camera?.model
        if let editor, editor.photo == ref, let edit = editor.copiedEdit(camera: camera) { return Clip(edit: edit, name: item.name) }
        guard let variant = await library.variant(ref.id, of: ref.key), !variant.deleted else { return nil }
        let raw = try await session.originalFile(for: ref.key)
        let edit = try await PasteReading.copy(variant, of: ref.key, raw: raw, library: library, camera: camera)
        return Clip(edit: edit, name: item.name)
    }

    // MARK: Pasting

    /// ⇧⌘V: pastes onto `targets` at once with the remembered choices.
    func paste(onto targets: [VariantRef]) {
        guard let clip, canPaste(onto: targets) else { return }
        start(clip, onto: targets, choices: .remembered(choicesKey))
    }

    /// ⌘V: the sheet, for `targets`.
    func askAndPaste(onto targets: [VariantRef]) {
        // Once: ⌘V can reach here from the key and from the menu item showing it.
        guard sheet == nil, let clip, canPaste(onto: targets) else { return }
        sheet = SheetRequest(clip: clip, targets: targets, choices: .remembered(choicesKey))
    }

    /// The sheet's Paste: these choices become the remembered ones.
    func paste(_ request: SheetRequest, choices: PasteChoices) {
        choices.remember(choicesKey)
        start(request.clip, onto: request.targets, choices: choices)
    }

    /// Applies `preset` to `targets` (the variants given, never a new one): a paste of its edit
    /// with its own choices, with the same progress and one Undo.
    func apply(_ preset: Preset, onto targets: [VariantRef]) {
        start(Clip(edit: preset.edit, name: preset.displayName), onto: targets, choices: preset.pasteChoices,
              applying: "“\(preset.displayName)”")
    }

    /// Sets each of `targets` to its own Auto, as the editor's Auto button does, with the same
    /// progress and one Undo.
    func applyAuto(onto targets: [VariantRef]) {
        start(applying: "Auto", onto: targets) { library, original, progress in
            await library.applyAuto(onto: targets, original: original, progress: progress)
        }
    }

    private func start(_ clip: Clip, onto refs: [VariantRef], choices: PasteChoices, applying: String? = nil) {
        start(applying: applying, onto: refs) { library, original, progress in
            await library.paste(clip.edit, choices: choices, onto: refs, original: original, progress: progress)
        }
    }

    /// Runs `operation` (a paste, a preset or Auto) on `refs`, the footer showing its progress
    /// and then what it did, with one Undo. `applying`: what the footer says is applied (a
    /// preset's name in quotes, or Auto); nil for a paste.
    private func start(applying: String?, onto refs: [VariantRef],
                       _ operation: @escaping (LightsmithLibrary, _ original: @escaping @Sendable (String) async throws -> URL,
                                               _ progress: @escaping @Sendable (PasteReading.Progress) -> Void) async -> PasteReading.Outcome) {
        guard !isRunning, !refs.isEmpty, let library = session.library else { return }
        isRunning = true
        status.progress = .init(phase: .running(done: 0, total: refs.count, autoFirst: 0), applying: applying)
        // The copy's line has said its piece; the run's line takes over.
        status.copy = nil
        run += 1
        let current = run
        worker = Task {
            // The photo open in the editor: what it hasn't saved yet goes first, so the paste
            // starts from it.
            if let editor, let photo = editor.photo, refs.contains(photo) { await editor.saveNow() }
            // Downloads don't refresh the Library one by one; it refreshes once at the end.
            let outcome = await operation(library, { [session] key in try await session.originalFile(for: key, refreshing: false) }) { p in
                Task { @MainActor in
                    guard self.run == current, self.isRunning else { return }
                    self.status.progress?.phase = .running(done: p.done, total: p.total, autoFirst: p.autoFirst)
                }
            }
            let names = await Self.names(outcome.failures.map(\.key), library: library)
            // One that wrote nothing leaves the last one's Undo.
            if !outcome.edit.writes.isEmpty { last = (outcome.edit, applying) }
            showInEditor(outcome.edit.writes.map { ($0.ref, $0.after) })
            session.changed()
            if run == current {
                status.progress = .init(phase: Task.isCancelled ? .stopped : .done(pasted: outcome.edit.writes.count),
                                        failures: outcome.failures.map { "\(names[$0.key] ?? $0.key): \($0.reason)" },
                                        applying: applying, wrote: !outcome.edit.writes.isEmpty)
            }
            isRunning = false
            worker = nil
        }
    }

    /// Takes the whole last paste back: each photo as it was before, the variants it made gone.
    /// A photo changed since is left as it is.
    func undo() {
        guard let (edit, applying) = last, canUndo, let library = session.library else { return }
        last = nil
        isRunning = true
        run += 1
        Task {
            // The photo open in the editor: a change it hasn't saved yet goes first, so undo sees
            // it and leaves that photo as it is, rather than putting the old recipe over it.
            if let editor, let photo = editor.photo, edit.writes.contains(where: { $0.ref == photo }) { await editor.saveNow() }
            let left = Set(await library.undo(edit))
            showInEditor(edit.writes.compactMap { w in w.before.flatMap { left.contains(w.ref) ? nil : (w.ref, $0) } })
            session.changed()
            status.progress = .init(phase: .undone(left: left.count), applying: applying)
            isRunning = false
        }
    }

    /// The photo open in the editor, if one of these, takes its new recipe as one undo step.
    private func showInEditor(_ recipes: [(VariantRef, BatchEdit.Recipe)]) {
        guard let editor, let photo = editor.photo, let recipe = recipes.first(where: { $0.0 == photo })?.1 else { return }
        editor.takeFromLibrary(settings: recipe.settings, auto: recipe.auto)
    }

    private static func names(_ keys: [String], library: LightsmithLibrary) async -> [String: String] {
        var names: [String: String] = [:]
        for key in keys { names[key] = await library.item(key)?.name }
        return names
    }

    func cancel() {
        worker?.cancel()
    }

    func dismiss() {
        guard !isRunning else { return }
        status.progress = nil
    }
}

/// The paste's line (the Mac's footer, the iPhone's banner), apart from the model so a paste's
/// progress redraws only it.
@MainActor
final class PasteStatus: ObservableObject {
    struct Progress: Equatable {
        enum Phase: Equatable {
            /// `autoFirst`: targets Auto runs on first (no baseline yet).
            case running(done: Int, total: Int, autoFirst: Int)
            case done(pasted: Int)
            case stopped
            /// `left`: photos changed since the paste, left as they were.
            case undone(left: Int)
        }
        var phase: Phase
        var failures: [String] = []
        /// What's applied, as the footer says it: a preset's name in quotes, or Auto; nil for a paste.
        var applying: String?
        /// This run wrote something, so its line offers Undo. One that wrote nothing keeps the
        /// last run's Undo (⌘Z), but doesn't offer it as its own.
        var wrote = false
    }

    @Published var progress: Progress?

    /// What ⌘C has: being read, then the photo it's from, until the next copy.
    enum Copy: Equatable {
        case reading(String)
        case copied(String, hasAuto: Bool)
    }

    @Published var copy: Copy?
}

extension PasteStatus.Progress {
    /// What the line says, the same on both apps: "Pasting 3 of 12", "Applied “Warm” to 12".
    var text: String {
        switch phase {
        case .running(let done, let total, let autoFirst):
            let verb = applying.map { "Applying \($0):" } ?? "Pasting"
            return "\(verb) \(min(done + 1, total)) of \(total)" + (autoFirst > 0 ? " · Auto runs first on \(autoFirst)" : "")
        // Every photo already as it would come out: nothing was written.
        case .done(0) where failures.isEmpty: return "Nothing to change: the photos already look like that"
        case .done(let n): return applying.map { "Applied \($0) to \(n)" } ?? "Pasted to \(n)"
        case .stopped: return applying.map { "\($0) stopped" } ?? "Paste stopped"
        case .undone(let left):
            let what = applying.map { "\($0) undone" } ?? "Paste undone"
            return left > 0 ? "\(what) · \(left) changed since, left as they are" : what
        }
    }

    /// "2 not pasted", when some couldn't be; `failures` says which and why.
    var failureText: String? {
        failures.isEmpty ? nil : "\(failures.count) not \(applying == nil ? "pasted" : "applied")"
    }

    /// Done or stopped: the run's Undo applies.
    var isFinished: Bool {
        switch phase {
        case .done, .stopped: return true
        case .running, .undone: return false
        }
    }
}

extension PasteStatus.Copy {
    var text: String {
        switch self {
        case .reading(let name): return "Copying the edit of \(name)…"
        case .copied(let name, _): return "Copied the edit of \(name)"
        }
    }
}

