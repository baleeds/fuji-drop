import AppKit
import FujiDropKit
import SwiftUI

// MARK: - The sheet

/// ⌘V (the prototype's option B): one Off · Fixed · Auto control per group with what it holds,
/// gradients, where it lands, Defaults.
struct PasteSheet: View {
    let request: PasteModel.SheetRequest
    /// The targets' cameras, for the mixed-camera warning.
    let cameras: Set<String>
    let paste: (PasteChoices) -> Void
    @State private var choices: PasteChoices
    @Environment(\.dismiss) private var dismiss

    init(request: PasteModel.SheetRequest, cameras: Set<String>, paste: @escaping (PasteChoices) -> Void) {
        self.request = request
        self.cameras = cameras
        self.paste = paste
        _choices = State(initialValue: request.choices)
    }

    private var edit: CopiedEdit { request.clip.edit }
    private var count: Int { request.targets.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Paste to \(count) \(count == 1 ? "photo" : "photos")").font(.headline)
                Text("From \(request.clip.name)").foregroundStyle(.secondary)
            }
            GroupModesGrid(edit: edit, choices: $choices)
            if let note = request.autoOffNote { SheetNote(text: note) }
            if let warning = request.mixedCameraWarning(cameras) { SheetNote(text: warning, warning: true) }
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
            let all = AllModesPicker(edit: edit, choices: $choices)
            GridRow {
                Text("All").fontWeight(.medium).frame(width: 100, alignment: .leading)
                Text("Every group at once").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                all.frame(width: all.offersAuto ? 180 : 120, alignment: .leading)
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
                    GroupModePicker(group: group, edit: edit, choices: $choices)
                        .frame(width: offersAuto ? 180 : 120, alignment: .leading)
                }
            }
        }
    }
}

// MARK: - The footer

/// The paste's progress in the Library's footer (after a divider), then what it did, with Undo.
struct PasteFooterItem: View {
    let paste: PasteModel
    @ObservedObject var status: PasteStatus

    init(paste: PasteModel) {
        self.paste = paste
        status = paste.status
    }

    var body: some View {
        if let copy = status.copy {
            Divider().frame(height: 12)
            switch copy {
            case .reading:
                ProgressView().controlSize(.small)
                Text(copy.text)
            case .copied(_, let hasAuto):
                Label(copy.text, systemImage: "doc.on.doc")
                    .help(hasAuto ? "Choose What to Paste… (⌘V) or Paste Edit (⇧⌘V) pastes it"
                                  : "It has no Auto to compare with, so it pastes as Fixed values")
            }
        }
        if let p = status.progress {
            Divider().frame(height: 12)
            switch p.phase {
            case .running(let done, let total, _):
                ProgressView(value: Double(done), total: Double(max(total, 1))).frame(width: 60)
                Text(p.text)
                Button("Stop") { paste.cancel() }.buttonStyle(.link)
            case .done, .stopped, .undone:
                Text(p.text)
                if let failed = p.failureText {
                    Text("· \(failed)").foregroundStyle(.orange).help(p.failures.joined(separator: "\n"))
                }
                if p.isFinished { PasteUndoButton(paste: paste) }
                Button("Close") { paste.dismiss() }.buttonStyle(.link)
            }
        }
    }
}

private struct PasteUndoButton: View {
    @ObservedObject var paste: PasteModel

    var body: some View {
        if paste.canUndo { Button("Undo") { paste.undo() }.buttonStyle(.link).help("Take it back on every photo (⌘Z)") }
    }
}

// MARK: - The sheet's host

extension View {
    /// The paste sheet and copy failures, over the Library.
    func pasteSheet(_ paste: PasteModel, cameras: @escaping ([VariantRef]) -> Set<String>) -> some View {
        modifier(PasteSheetHost(paste: paste, cameras: cameras))
    }
}

private struct PasteSheetHost: ViewModifier {
    @ObservedObject var paste: PasteModel
    let cameras: ([VariantRef]) -> Set<String>

    func body(content: Content) -> some View {
        content
            .sheet(item: $paste.sheet) { request in
                PasteSheet(request: request, cameras: cameras(request.targets)) { paste.paste(request, choices: $0) }
            }
            .failureAlert($paste.failure)
    }
}

