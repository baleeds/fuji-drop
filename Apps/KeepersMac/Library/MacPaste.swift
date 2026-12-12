import AppKit
import FujiDropKit
import SwiftUI

/// Copy and paste of edits on the Mac (docs/PRESETS-PLAN.md, B4). ⌘C copies an edit: the open
/// photo's in the editor, the shown variant in the viewer, the one selected moment's first
/// keeper's main variant in the grid. ⌘V opens the sheet to choose Off · Fixed · Auto per
/// group first; ⇧⌘V pastes at once with the last choices. Targets: every keeper of the grid's
/// selected moments (main variants), or the photo open. The paste itself is the kit's (`KeepersLibrary.paste`); here are the keys,
/// the sheet, and the footer's progress with one Undo for the whole paste.
@MainActor
final class MacPasteModel: ObservableObject {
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
    /// The last paste, until undone or replaced.
    /// The last paste and what it applied (`start`'s `applying`), until undone or replaced.
    @Published private var last: (edit: BatchEdit, applying: String?)?
    /// The footer's line: watched there alone, so each photo pasted redraws only the footer.
    let status = PasteStatus()
    private var worker: Task<Void, Never>?
    private var run = 0

    let session: LibrarySession
    let editor: MacEditorModel

    init(session: LibrarySession, editor: MacEditorModel) {
        self.session = session
        self.editor = editor
    }

    var canUndo: Bool { last != nil && !isRunning }

    /// Whether ⌘V (or the sheet) can paste onto `targets` now.
    func canPaste(onto targets: [VariantRef]) -> Bool { clip != nil && !copying && !isRunning && !targets.isEmpty }

    /// The choices ⇧⌘V pastes with: the last ones pasted with, here on this Mac.
    static let choicesKey = "mac.paste.choices"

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
            let name = await library.item(ref.key)?.name ?? ref.key
            if copies == current { status.copy = .reading(name) }
            do {
                let read = try await self.read(ref, library: library)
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
    /// variant is gone. A new preset is made from this too.
    func read(_ ref: VariantRef, library: KeepersLibrary) async throws -> Clip? {
        guard let item = await library.item(ref.key) else { return nil }
        let camera = item.camera?.model
        if editor.photo == ref, let edit = editor.copiedEdit(camera: camera) { return Clip(edit: edit, name: item.name) }
        guard let variant = await library.variant(ref.id, of: ref.key), !variant.deleted else { return nil }
        let raw = try await session.originalFile(for: ref.key)
        let edit = try await PasteReading.copy(variant, of: ref.key, raw: raw, library: library, camera: camera)
        return Clip(edit: edit, name: item.name)
    }

    // MARK: Pasting

    /// ⇧⌘V: pastes onto `targets` at once with the remembered choices.
    func paste(onto targets: [VariantRef]) {
        guard let clip, canPaste(onto: targets) else { return }
        start(clip, onto: targets, choices: .remembered(Self.choicesKey))
    }

    /// ⌘V: the sheet, for `targets`.
    func askAndPaste(onto targets: [VariantRef]) {
        // Once: ⌘V can reach here from the key and from the menu item showing it.
        guard sheet == nil, let clip, canPaste(onto: targets) else { return }
        sheet = SheetRequest(clip: clip, targets: targets)
    }

    /// The sheet's Paste: these choices become the remembered ones.
    func paste(_ request: SheetRequest, choices: PasteChoices) {
        choices.remember(Self.choicesKey)
        start(request.clip, onto: request.targets, choices: choices)
    }

    /// Applies `preset` to `targets`: a paste of its edit with its own choices, on their main
    /// variants, with the same progress and one Undo.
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
                       _ operation: @escaping (KeepersLibrary, _ original: @escaping @Sendable (String) async throws -> URL,
                                               _ progress: @escaping @Sendable (PasteReading.Progress) -> Void) async -> PasteReading.Outcome) {
        guard !isRunning, !refs.isEmpty, let library = session.library else { return }
        isRunning = true
        status.progress = .init(phase: .running(done: 0, total: refs.count, autoFirst: 0), applying: applying)
        run += 1
        let current = run
        worker = Task {
            // The photo open in the editor: what it hasn't saved yet goes first, so the paste
            // starts from it.
            if let photo = editor.photo, refs.contains(photo) { await editor.saveNow() }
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
                                        applying: applying)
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
            let left = Set(await library.undo(edit))
            showInEditor(edit.writes.compactMap { w in w.before.flatMap { left.contains(w.ref) ? nil : (w.ref, $0) } })
            session.changed()
            status.progress = .init(phase: .undone(left: left.count), applying: applying)
            isRunning = false
        }
    }

    /// The photo open in the editor, if one of these, takes its new recipe as one undo step.
    private func showInEditor(_ recipes: [(VariantRef, BatchEdit.Recipe)]) {
        guard let photo = editor.photo, let recipe = recipes.first(where: { $0.0 == photo })?.1 else { return }
        editor.takeFromLibrary(settings: recipe.settings, auto: recipe.auto)
    }

    private static func names(_ keys: [String], library: KeepersLibrary) async -> [String: String] {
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

/// The paste's line in the footer, apart from the model so a paste's progress redraws only it.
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
    }

    @Published var progress: Progress?

    /// What ⌘C has: being read, then the photo it's from, until the next copy.
    enum Copy: Equatable {
        case reading(String)
        case copied(String, hasAuto: Bool)
    }

    @Published var copy: Copy?
}

// MARK: - The sheet

/// ⌘V (the prototype's option B): one Off · Fixed · Auto control per group with what it holds,
/// gradients, where it lands, Defaults.
struct PasteSheet: View {
    let request: MacPasteModel.SheetRequest
    /// The targets' cameras, for the mixed-camera warning.
    let cameras: Set<String>
    let paste: (PasteChoices) -> Void
    @State private var choices = PasteChoices.remembered(MacPasteModel.choicesKey)
    @Environment(\.dismiss) private var dismiss

    private var edit: CopiedEdit { request.clip.edit }
    private var count: Int { request.targets.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Paste to \(count) \(count == 1 ? "photo" : "photos")").font(.headline)
                Text("From \(request.clip.name)").foregroundStyle(.secondary)
            }
            GroupModesGrid(edit: edit, choices: $choices)
            if !edit.hasAuto {
                SheetNote(text: "Auto is off: \(request.clip.name) has no Auto to compare with, so those groups paste Fixed.")
            }
            if edit.mixesCameras(cameras) {
                SheetNote(text: "These photos aren't all from the camera \(request.clip.name) was taken with. Their base exposures differ, so Fixed Light lands differently on each; Auto Light avoids that.", warning: true)
            }
            HStack {
                Picker("Apply to", selection: $choices.newVariant) {
                    Text("Main variant").tag(false)
                    Text("New variant").tag(true)
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .fixedSize()
                Spacer()
                Button("Defaults") { choices = .defaults }
                    .help("Back to the original choices")
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Paste to \(count)") {
                    paste(choices)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680)
    }
}

/// A line under a sheet's groups: why Auto is off, or (`warning`) the mixed-camera warning.
struct SheetNote: View {
    let text: String
    var warning = false

    var body: some View {
        Label(text, systemImage: warning ? "exclamationmark.triangle" : "info.circle")
            .foregroundStyle(warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One Off · Fixed · Auto control per group (Look: Off · As Is) with the numbers it applies,
/// under an All row that sets every group at once, then gradients when Regions is on: the
/// paste sheet's and the preset sheet's. Auto is offered only where `edit` has a baseline to
/// compare with (Geometry always).
struct GroupModesGrid: View {
    let edit: CopiedEdit
    @Binding var choices: PasteChoices

    var body: some View {
        grid
        if choices[.regions] != .off {
            Toggle("Include gradients and masks combined with them", isOn: $choices.gradients)
        }
    }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
            let anyAuto = EditSettings.Group.allCases.contains(where: edit.offersAuto)
            GridRow {
                Text("All").fontWeight(.medium).frame(width: 100, alignment: .leading)
                Text("Every group at once").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Picker("All", selection: allModes) {
                    Text("Off").tag(GroupMode?.some(.off))
                    Text("Fixed").tag(GroupMode?.some(.fixed))
                    if anyAuto { Text("Auto").tag(GroupMode?.some(.auto)) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: anyAuto ? 180 : 120, alignment: .leading)
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(EditSettings.Group.allCases, id: \.self) { group in
                let offersAuto = edit.offersAuto(group)
                GridRow {
                    Text(group.title).frame(width: 100, alignment: .leading)
                    Text(edit.summary(group, mode: edit.mode(group, in: choices)))
                        .foregroundStyle(choices[group] == .off ? .tertiary : .secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Picker(group.title, selection: mode(group)) {
                        Text("Off").tag(GroupMode.off)
                        Text(group.takesAuto ? "Fixed" : "As Is").tag(GroupMode.fixed)
                        if offersAuto { Text("Auto").tag(GroupMode.auto) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: offersAuto ? 180 : 120, alignment: .leading)
                }
            }
        }
    }

    /// The control shows the mode it pastes with (Auto as Fixed when there's no baseline to
    /// compare with), but a choice left alone stays as remembered.
    private func mode(_ group: EditSettings.Group) -> Binding<GroupMode> {
        Binding(get: { edit.mode(group, in: choices) }, set: { choices[group] = $0 })
    }

    /// The All row: Off or Fixed sets every group so; Auto sets every group that offers it
    /// (the rest Fixed). Shows nothing picked when the groups differ.
    private var allModes: Binding<GroupMode?> {
        let groups = EditSettings.Group.allCases
        let auto = { (g: EditSettings.Group) in edit.offersAuto(g) ? GroupMode.auto : .fixed }
        return Binding(get: {
            let modes = groups.map { edit.mode($0, in: choices) }
            if modes.allSatisfy({ $0 == .off }) { return .off }
            if modes.allSatisfy({ $0 == .fixed }) { return .fixed }
            if modes.contains(.auto), groups.allSatisfy({ edit.mode($0, in: choices) == auto($0) }) { return .auto }
            return nil
        }, set: { mode in
            guard let mode else { return }
            // Changed on a copy and set once: through a binding, each group set on its own
            // started from the choices before the last one, so only the last group moved.
            var all = choices
            for g in groups { all[g] = mode == .auto ? auto(g) : mode }
            choices = all
        })
    }
}

// MARK: - The footer

/// The paste's progress in the Library's footer (after a divider), then what it did, with Undo.
struct PasteFooterItem: View {
    let paste: MacPasteModel
    @ObservedObject var status: PasteStatus

    init(paste: MacPasteModel) {
        self.paste = paste
        status = paste.status
    }

    var body: some View {
        if let copy = status.copy {
            Divider().frame(height: 12)
            switch copy {
            case .reading(let name):
                ProgressView().controlSize(.small)
                Text("Copying the edit of \(name)…")
            case .copied(let name, let hasAuto):
                Label("Copied the edit of \(name)", systemImage: "doc.on.doc")
                    .help(hasAuto ? "Choose What to Paste… (⌘V) or Paste Edit (⇧⌘V) pastes it"
                                  : "It has no Auto to compare with, so it pastes as Fixed values")
            }
        }
        if let p = status.progress {
            Divider().frame(height: 12)
            switch p.phase {
            case .running(let done, let total, let autoFirst):
                ProgressView(value: Double(done), total: Double(max(total, 1))).frame(width: 60)
                let verb = p.applying.map { "Applying \($0):" } ?? "Pasting"
                Text("\(verb) \(min(done + 1, total)) of \(total)" + (autoFirst > 0 ? " · Auto runs first on \(autoFirst)" : ""))
                Button("Stop") { paste.cancel() }.buttonStyle(.link)
            case .done, .stopped:
                switch (p.phase, p.applying) {
                // Every photo already as it would come out: nothing was written.
                case (.done(0), _) where p.failures.isEmpty: Text("Nothing to change: the photos already look like that")
                case (.done(let n), let what?): Text("Applied \(what) to \(n)")
                case (.done(let n), nil): Text("Pasted to \(n)")
                case (_, let what?): Text("\(what) stopped")
                default: Text("Paste stopped")
                }
                if !p.failures.isEmpty {
                    Text("· \(p.failures.count) not \(p.applying == nil ? "pasted" : "applied")").foregroundStyle(.orange)
                        .help(p.failures.joined(separator: "\n"))
                }
                PasteUndoButton(paste: paste)
                Button("Close") { paste.dismiss() }.buttonStyle(.link)
            case .undone(let left):
                let what = p.applying.map { "\($0) undone" } ?? "Paste undone"
                Text(left > 0 ? "\(what) · \(left) changed since, left as they are" : what)
                Button("Close") { paste.dismiss() }.buttonStyle(.link)
            }
        }
    }
}

private struct PasteUndoButton: View {
    @ObservedObject var paste: MacPasteModel

    var body: some View {
        if paste.canUndo { Button("Undo") { paste.undo() }.buttonStyle(.link).help("Take it back on every photo (⌘Z)") }
    }
}

// MARK: - The sheet's host

extension View {
    /// The paste sheet and copy failures, over the Library.
    func pasteSheet(_ paste: MacPasteModel, cameras: @escaping ([VariantRef]) -> Set<String>) -> some View {
        modifier(PasteSheetHost(paste: paste, cameras: cameras))
    }
}

private struct PasteSheetHost: ViewModifier {
    @ObservedObject var paste: MacPasteModel
    let cameras: ([VariantRef]) -> Set<String>

    func body(content: Content) -> some View {
        content
            .sheet(item: $paste.sheet) { request in
                PasteSheet(request: request, cameras: cameras(request.targets)) { paste.paste(request, choices: $0) }
            }
            .failureAlert($paste.failure)
    }
}

extension View {
    /// "Couldn't do that", with `message`, while there is one; OK clears it.
    func failureAlert(_ message: Binding<String?>) -> some View {
        alert("Couldn't do that", isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            Button("OK") { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

/// A menu item's label for what lands on `count` photos: "Paste Edit", or "Paste Edit to 3".
func menuLabel(_ verb: String, count: Int) -> String {
    count > 1 ? "\(verb) to \(count)" : verb
}

