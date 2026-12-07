import FujiDropKit
import SwiftUI

/// What the viewer and the editor share, so crossing from one to the other keeps every button
/// where it was: ‹ › in the same place, Export… next to the mode button, and the mode button
/// last, Edit in the viewer and Done (prominent) in the editor. Only the editor's own tools come
/// and go between them.
extension LibraryListing.Keeper {
    /// Why this keeper can only be viewed, not edited, right now: the editor works on the
    /// original RAW only. Nil when it can be edited (an original in the cloud is downloaded first).
    var viewOnlyReason: String? {
        switch originalStatus {
        case .missing: return "The original RAW isn't in the library, so this photo can only be viewed. Find it to edit."
        case .notArrivedYet: return "The original RAW is still on its way from another device. Editing opens once it arrives."
        case .onDevice, .inCloud, .waitingToUpload: return nil
        }
    }

    /// The Edit button's tooltip.
    var editHelp: String {
        switch originalStatus {
        case .missing: return "Editing needs the original RAW: Find Original… first (E)"
        case .notArrivedYet: return "Editing needs the original RAW, still on its way (E)"
        case .inCloud: return "Edit this photo, then the rest of its day: the original downloads first (E)"
        case .onDevice, .waitingToUpload: return "Edit this photo, then the rest of its day (E)"
        }
    }
}

/// ‹ › in the toolbar: the viewer pages through everything the sidebar shows, the editor
/// through the open day.
struct PagingButtons: View {
    let index: Int
    let count: Int
    /// What ‹ › move to, for their tooltips.
    var scope = "photo"
    let page: (Int) -> Void

    var body: some View {
        ControlGroup {
            Button("Previous", systemImage: "chevron.left") { page(-1) }
                .disabled(index <= 0)
                .help("Previous \(scope) (←)")
            Button("Next", systemImage: "chevron.right") { page(1) }
                .disabled(index >= count - 1)
                .help("Next \(scope) (→)")
        }
        .controlGroupStyle(.navigation)
    }
}

/// The mode button, last in the toolbar: Edit in the viewer, Done in the editor. The one place
/// to cross the line between looking and editing, whichever side you're on.
struct EditModeButton: View {
    let editing: Bool
    var help = ""
    let toggle: () -> Void

    var body: some View {
        if editing {
            Button(action: toggle) { Text("Done").padding(.horizontal, 4) }
                .buttonStyle(.borderedProminent)
                .help("Finish editing: back to the viewer (E or Esc). Every change is already saved.")
        } else {
            Button(action: toggle) { Label("Edit", systemImage: "slider.horizontal.3").labelStyle(.titleAndIcon) }
                .help(help)
        }
    }
}

/// The bar over a photo the editor can't open: the picture stays in view (the Library's
/// preview), with what's wrong and the way to fix it.
struct ViewOnlyBar: View {
    let keeper: LibraryListing.Keeper
    /// Why opening failed, when it wasn't the original's status.
    let reason: String
    let findOriginal: () -> Void
    let retry: () -> Void

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                Image(systemName: keeper.originalStatus == .notArrivedYet ? "clock" : "exclamationmark.triangle.fill")
                    .foregroundStyle(keeper.originalStatus == .notArrivedYet ? Color.secondary : Color.orange)
                Text(keeper.viewOnlyReason ?? "Can't edit this photo: \(reason)")
                    .fixedSize(horizontal: false, vertical: true)
                switch keeper.originalStatus {
                case .missing: Button("Find Original…", action: findOriginal)
                case .notArrivedYet: EmptyView()
                case .onDevice, .inCloud, .waitingToUpload: Button("Try Again", action: retry)
                }
            }
            .font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: 560)
            .padding(20)
        }
    }
}
