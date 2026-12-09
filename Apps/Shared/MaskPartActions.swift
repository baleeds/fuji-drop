import FujiDropKit
import SwiftUI

/// What a mask's part menu acts through (both editors' models).
@MainActor
protocol MaskPartEditing: AnyObject {
    func setSelectionMode(_ mode: MaskSelection.Mode, of selection: MaskSelection, in item: MaskItem)
    func invertSelection(_ selection: MaskSelection, in item: MaskItem)
    func removeSelection(_ selection: MaskSelection, from item: MaskItem)
    func regenerateMasks(_ groups: Set<String>?)
    /// Whether this photo's masks can be regenerated at all (a library photo's).
    var offersRegenerate: Bool { get }
    var canRegenerateMasks: Bool { get }
}

/// A part's actions in the Selection strip (its ⋯, a right-click or long press; both editors):
/// Add or Subtract and Remove but for the first, Invert, a found one's Regenerate.
struct MaskPartActions<Model: MaskPartEditing>: View {
    let model: Model
    let selection: MaskSelection
    let item: MaskItem
    let first: Bool

    var body: some View {
        if !first {
            ForEach([MaskSelection.Mode.add, .subtract], id: \.self) { mode in
                Button(mode.title, systemImage: mode.systemImage) { model.setSelectionMode(mode, of: selection, in: item) }
                    .disabled(selection.mode == mode)
            }
            Divider()
        }
        Button(selection.inverted ? "Don't Invert" : "Invert", systemImage: "circle.lefthalf.filled") {
            model.invertSelection(selection, in: item)
        }
        if let ref = selection.autoMask, model.offersRegenerate {
            Button { model.regenerateMasks([ref.group]) } label: {
                Label("Regenerate \(selection.region.title)", systemImage: "arrow.triangle.2.circlepath")
                #if os(iOS)
                Text("Every mask using it changes, in every variant")
                #endif
            }
            .disabled(!model.canRegenerateMasks)
            .help("Find it again: every mask using it changes, in every variant of this photo")
        }
        if !first {
            Divider()
            // Red, as a destructive action is, not the accent (which a menu's icons take).
            Button("Remove", systemImage: "trash", role: .destructive) { model.removeSelection(selection, from: item) }
                .tint(.red)
        }
    }
}
