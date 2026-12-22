#if os(macOS)
import AppKit
#endif
import LightsmithKit
import SwiftUI

// Typing in the apps: one way to ask for a name, and a text field's keys left to it.

extension View {
    /// Rename…'s alert, the same everywhere (a variant, a mask, a refined stock; the Mac and
    /// the iPhone): `title` over a Name field that starts on `name`, Rename and Cancel. Up while
    /// `item` is set; Rename hands the field's text to `rename` as typed (each caller decides
    /// what an empty name means).
    func renameAlert<Item: Identifiable>(_ title: @escaping (Item) -> String, item: Binding<Item?>,
                                         name: @escaping (Item) -> String, message: String? = nil,
                                         rename: @escaping (Item, String) -> Void) -> some View {
        modifier(RenameAlert(title: title, item: item, name: name, message: message, rename: rename))
    }
}

private struct RenameAlert<Item: Identifiable>: ViewModifier {
    let title: (Item) -> String
    @Binding var item: Item?
    let name: (Item) -> String
    let message: String?
    let rename: (Item, String) -> Void
    @State private var text = ""

    func body(content: Content) -> some View {
        content
            .alert(item.map(title) ?? "", isPresented: Binding(get: { item != nil }, set: { if !$0 { item = nil } }),
                   presenting: item) { item in
                TextField("Name", text: $text)
                Button("Rename") { rename(item, text) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                if let message { Text(message) }
            }
            .onChange(of: item?.id, initial: true) { if let item { text = name(item) } }
    }
}

extension MaskItem {
    /// Under Rename Mask's field.
    static let renameNote = "Leave it empty for the mask's own name."
}

#if os(macOS)
extension NSApplication {
    /// A text field (the Refinery's stock name, Settings' fields…) is being typed in: its keys
    /// are its own, not the Library's or the editor's. SwiftUI hands a key to an ancestor's
    /// `onKeyPress` even while a text field inside it has focus, so each handler over one asks
    /// this first.
    var isTyping: Bool { keyWindow?.firstResponder is NSText }
}
#endif

/// A ⌘ key a button owns (Copy Edit's ⌘C, Undo's ⌘Z…) that a text field has a use for too.
/// SwiftUI gives the button the key ahead of the field, so the button's action asks this first:
/// while a field is typed in, the key does the field's Copy, Paste, Undo… instead, and this says
/// so. A click on the button (from a menu) is always the button's.
enum TextKeys {
    static func handled(_ shortcut: KeyboardShortcut?) -> Bool {
        #if os(macOS)
        guard let shortcut, NSApp.currentEvent?.type == .keyDown, NSApp.isTyping,
              let action = action(shortcut) else { return false }
        _ = NSApp.sendAction(action, to: nil, from: nil)
        return true
        #else
        return false
        #endif
    }

    #if os(macOS)
    private static func action(_ shortcut: KeyboardShortcut) -> Selector? {
        let shift = shortcut.modifiers.contains(.shift)
        guard shortcut.modifiers.subtracting(.shift) == .command else { return nil }
        switch shortcut.key.character {
        case "c" where !shift: return #selector(NSText.copy(_:))
        case "x" where !shift: return #selector(NSText.cut(_:))
        case "v": return shift ? #selector(NSTextView.pasteAsPlainText(_:)) : #selector(NSText.paste(_:))
        case "a" where !shift: return #selector(NSText.selectAll(_:))
        case "z": return shift ? Selector(("redo:")) : Selector(("undo:"))
        case KeyEquivalent.delete.character where !shift: return #selector(NSResponder.deleteToBeginningOfLine(_:))
        default: return nil
        }
    }
    #endif
}
