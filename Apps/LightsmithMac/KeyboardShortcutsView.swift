import SwiftUI

/// Help › Keyboard Shortcuts: the Library's and the editor's keys in one window. Culling shows
/// its own along its bottom edge.
struct KeyboardShortcutsView: View {
    static let windowID = "keyboard-shortcuts"

    private static let sections: [(title: String, keys: [(String, String)])] = [
        ("Library", [
            ("← →", "Previous or next photo"),
            ("↵", "Gallery: the selected photo large"),
            ("Esc", "Back to the grid"),
            ("E", "Edit, or Done"),
            ("⌘A", "Select all"),
            ("⌘C", "Copy the edit"),
            ("⌘V", "Paste, choosing what"),
            ("⇧⌘V", "Paste the whole edit"),
            ("⌘Z", "Undo the last paste"),
            ("⌘E", "Export…"),
            ("⌘⌫", "Delete"),
        ]),
        ("Editor", [
            ("← →", "Next photo (the edit is saved)"),
            ("A", "Auto, or back to the edit before it"),
            ("C", "Crop (again: Done)"),
            ("R", "Remove (again: Done)"),
            ("↵", "Done in Crop; in Remove, remove what's marked"),
            ("Esc", "Cancel Crop or Remove (Remove: clears what's marked first)"),
            ("⇧R", "Scopes area"),
            ("\\", "Before: the page shown as its Reset would leave it"),
            ("⇧\\", "Before: the whole photo before this edit"),
            ("Space  ⇧Space", "Before, while held (⇧: the whole photo)"),
            ("Y  ⇧Y", "Split: before and after side by side (⇧: the whole photo)"),
            ("[ ]", "Brush smaller or larger"),
            ("{ }", "Brush feather less or more"),
            ("⌘1, ⌘2 …", "The panel's tabs (ends Crop or Remove with Done)"),
            ("⌘Z  ⇧⌘Z", "Undo, redo"),
            ("⌘D", "New variant"),
            ("Click", "Zoom"),
            ("E or Esc", "Done"),
        ]),
    ]

    var body: some View {
        HStack(alignment: .top, spacing: 32) {
            ForEach(Self.sections, id: \.title) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.title).font(.headline)
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        ForEach(section.keys, id: \.0) { key, what in
                            GridRow {
                                Text(verbatim: key).monospaced().foregroundStyle(.secondary)
                                    .gridColumnAlignment(.trailing)
                                Text(what)
                            }
                        }
                    }
                }
            }
        }
        .padding(24)
        .fixedSize()
    }
}

/// Help › Keyboard Shortcuts.
struct KeyboardShortcutsButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Keyboard Shortcuts") { openWindow(id: KeyboardShortcutsView.windowID) }
    }
}
