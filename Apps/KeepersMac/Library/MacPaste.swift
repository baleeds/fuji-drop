import AppKit
import FujiDropKit
import SwiftUI

/// Copy and paste of edits on the Mac (docs/PRESETS-PLAN.md, B4). ⌘C copies an edit: the open
/// photo's in the editor, the shown variant in the viewer, the one selected keeper's main
/// variant in the grid. ⌘V pastes it at once with the last choices; ⇧⌘V opens the sheet to
/// choose Off · Fixed · Auto per group first. Targets: the grid's selection (main variants), or
/// the photo open. The paste itself is the kit's (`KeepersLibrary.paste`); here are the keys,
/// the sheet, and the footer's progress with one Undo for the whole paste.
@MainActor
final class MacPasteModel: ObservableObject {
    /// What ⌘C copied, and from which photo.
    struct Clip {
        var edit: CopiedEdit
        var name: String
    }

    /// The sheet (⇧⌘V): what it pastes, onto which targets.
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
    @Published private var lastPaste: BatchEdit?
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

    var canUndo: Bool { lastPaste != nil && !isRunning }

    /// Whether ⌘V (or the sheet) can paste onto `targets` now.
    func canPaste(onto targets: [VariantRef]) -> Bool { clip != nil && !copying && !isRunning && !targets.isEmpty }

    /// The choices ⌘V pastes with: the last ones pasted with, here on this Mac.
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
            guard let item = await library.item(ref.key) else { return }
            let camera = item.camera?.model
            if editor.photo == ref, let edit = editor.copiedEdit(camera: camera) {
                if copies == current { clip = Clip(edit: edit, name: item.name) }
                return
            }
            guard let variant = await library.variant(ref.id, of: ref.key), !variant.deleted else { return }
            do {
                let raw = try await session.originalFile(for: ref.key)
                let edit = try await PasteReading.copy(variant, of: ref.key, raw: raw, library: library, camera: camera)
                if copies == current { clip = Clip(edit: edit, name: item.name) }
            } catch {
                if copies == current { failure = "Couldn't copy the edit of \(item.name): \(error.localizedDescription)" }
            }
        }
    }

    // MARK: Pasting

    /// ⌘V: pastes onto `targets` with the remembered choices.
    func paste(onto targets: [VariantRef]) {
        guard let clip, canPaste(onto: targets) else { return }
        start(clip, onto: targets, choices: .remembered(Self.choicesKey))
    }

    /// ⇧⌘V: the sheet, for `targets`.
    func askAndPaste(onto targets: [VariantRef]) {
        guard let clip, canPaste(onto: targets) else { return }
        sheet = SheetRequest(clip: clip, targets: targets)
    }

    /// The sheet's Paste: these choices become the remembered ones.
    func paste(_ request: SheetRequest, choices: PasteChoices) {
        choices.remember(Self.choicesKey)
        start(request.clip, onto: request.targets, choices: choices)
    }

    private func start(_ clip: Clip, onto refs: [VariantRef], choices: PasteChoices) {
        guard !isRunning, !refs.isEmpty, let library = session.library else { return }
        isRunning = true
        status.progress = .init(phase: .running(done: 0, total: refs.count, autoFirst: 0))
        run += 1
        let current = run
        worker = Task {
            // The photo open in the editor: what it hasn't saved yet goes first, so the paste
            // starts from it.
            if let photo = editor.photo, refs.contains(photo) { await editor.saveNow() }
            // Downloads don't refresh the Library one by one; it refreshes once at the end.
            let outcome = await library.paste(clip.edit, choices: choices, onto: refs,
                                              original: { [session] key in try await session.originalFile(for: key, refreshing: false) },
                                              progress: { p in
                                                  Task { @MainActor in
                                                      guard self.run == current, self.isRunning else { return }
                                                      self.status.progress?.phase = .running(done: p.done, total: p.total, autoFirst: p.autoFirst)
                                                  }
                                              })
            let names = await Self.names(outcome.failures.map(\.key), library: library)
            // One that wrote nothing leaves the last one's Undo.
            if !outcome.edit.writes.isEmpty { lastPaste = outcome.edit }
            showInEditor(outcome.edit.writes.map { ($0.ref, $0.after) })
            session.changed()
            if run == current {
                status.progress = .init(phase: Task.isCancelled ? .stopped : .done(pasted: outcome.edit.writes.count),
                                        failures: outcome.failures.map { "\(names[$0.key] ?? $0.key): \($0.reason)" })
            }
            isRunning = false
            worker = nil
        }
    }

    /// Takes the whole last paste back: each photo as it was before, the variants it made gone.
    /// A photo changed since is left as it is.
    func undo() {
        guard let edit = lastPaste, canUndo, let library = session.library else { return }
        lastPaste = nil
        isRunning = true
        run += 1
        Task {
            let left = Set(await library.undo(edit))
            showInEditor(edit.writes.compactMap { w in w.before.flatMap { left.contains(w.ref) ? nil : (w.ref, $0) } })
            session.changed()
            status.progress = .init(phase: .undone(left: left.count))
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
    }

    @Published var progress: Progress?
}

// MARK: - The sheet

/// ⇧⌘V (the prototype's option B): one Off · Fixed · Auto control per group with what it holds,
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
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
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
            if choices[.regions] != .off {
                Toggle("Include gradients and masks combined with them", isOn: $choices.gradients)
            }
            if !edit.hasAuto {
                note("Auto is off: \(request.clip.name) has no Auto to compare with, so those groups paste Fixed.", warning: false)
            }
            if edit.mixesCameras(cameras) {
                note("These photos aren't all from the camera \(request.clip.name) was taken with. Their base exposures differ, so Fixed Light lands differently on each; Auto Light avoids that.", warning: true)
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

    /// The control shows the mode it pastes with (Auto as Fixed when there's no baseline to
    /// compare with), but a choice left alone stays as remembered.
    private func mode(_ group: EditSettings.Group) -> Binding<GroupMode> {
        Binding(get: { edit.mode(group, in: choices) }, set: { choices[group] = $0 })
    }

    private func note(_ text: String, warning: Bool) -> some View {
        Label(text, systemImage: warning ? "exclamationmark.triangle" : "info.circle")
            .foregroundStyle(warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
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
        if let p = status.progress {
            Divider().frame(height: 12)
            switch p.phase {
            case .running(let done, let total, let autoFirst):
                ProgressView(value: Double(done), total: Double(max(total, 1))).frame(width: 60)
                Text("Pasting \(min(done + 1, total)) of \(total)" + (autoFirst > 0 ? " · Auto runs first on \(autoFirst)" : ""))
                Button("Stop") { paste.cancel() }.buttonStyle(.link)
            case .done, .stopped:
                if case .done(let pasted) = p.phase { Text("Pasted to \(pasted)") } else { Text("Paste stopped") }
                if !p.failures.isEmpty {
                    Text("· \(p.failures.count) not pasted").foregroundStyle(.orange)
                        .help(p.failures.joined(separator: "\n"))
                }
                PasteUndoButton(paste: paste)
                Button("Close") { paste.dismiss() }.buttonStyle(.link)
            case .undone(let left):
                Text(left > 0 ? "Paste undone · \(left) changed since, left as they are" : "Paste undone")
                Button("Close") { paste.dismiss() }.buttonStyle(.link)
            }
        }
    }
}

private struct PasteUndoButton: View {
    @ObservedObject var paste: MacPasteModel

    var body: some View {
        if paste.canUndo { Button("Undo") { paste.undo() }.buttonStyle(.link).help("Take the whole paste back (⌘Z)") }
    }
}

// MARK: - Keys, menus and the sheet's host

extension View {
    /// ⌘C copies `source`'s edit, ⌘V pastes onto `targets`, ⇧⌘V asks first; ⌘Z takes the last
    /// paste back where `undo` (the grid and the viewer; in the editor ⌘Z is the editor's, and
    /// a paste there is one of its steps). A text field takes its own ⌘C and ⌘V before these.
    func pasteKeys(_ paste: MacPasteModel, source: @escaping () -> VariantRef?, targets: @escaping () -> [VariantRef],
                   undo: Bool) -> some View {
        onKeyPress(characters: .init(charactersIn: "cCvVzZ"), phases: .down) { press in
            guard press.modifiers.contains(.command), press.modifiers.isDisjoint(with: [.control, .option]) else { return .ignored }
            let shift = press.modifiers.contains(.shift)
            switch press.characters.lowercased() {
            case "c":
                guard !shift, let ref = source() else { return .ignored }
                paste.copy(ref)
            case "v":
                let refs = targets()
                guard paste.canPaste(onto: refs) else { return .ignored }
                if shift { paste.askAndPaste(onto: refs) } else { paste.paste(onto: refs) }
            default:
                guard undo, !shift, paste.canUndo else { return .ignored }
                paste.undo()
            }
            return .handled
        }
    }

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
            .alert("Couldn't do that", isPresented: Binding(get: { paste.failure != nil }, set: { if !$0 { paste.failure = nil } })) {
                Button("OK") { paste.failure = nil }
            } message: {
                Text(paste.failure ?? "")
            }
    }
}

/// Copy Edit, Paste Edit and Paste Edit… for a menu: the same as ⌘C, ⌘V and ⇧⌘V there.
/// `targets` is only worked out when one is clicked (a grid builds a menu per tile).
struct PasteMenuItems: View {
    @ObservedObject var paste: MacPasteModel
    let source: VariantRef?
    /// How many photos a paste lands on, for the label.
    let count: Int
    /// Pastes onto the selection: labelled so rather than counted.
    var selected = false
    let targets: () -> [VariantRef]

    var body: some View {
        Button("Copy Edit") { if let source { paste.copy(source) } }
            .disabled(source == nil)
        let ready = paste.clip != nil && !paste.copying && !paste.isRunning && count > 0
        let label = selected ? "Paste Edit to Selected" : count > 1 ? "Paste Edit to \(count)" : "Paste Edit"
        Button(label) { paste.paste(onto: targets()) }
            .disabled(!ready)
            .help(paste.clip.map { "Paste the edit copied from \($0.name), with the last choices (⌘V)" } ?? "Copy an edit first (⌘C)")
        Button(label + "…") { paste.askAndPaste(onto: targets()) }
            .disabled(!ready)
            .help("Choose what to paste first (⇧⌘V)")
    }
}
