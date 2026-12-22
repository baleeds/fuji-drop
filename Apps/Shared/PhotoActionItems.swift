import LightsmithKit
import SwiftUI

/// The Library's actions (`PhotoAction`) as menu items, the same on the Mac and the iPhone: in
/// `sections` (a divider between each), each with its title, icon and key, greyed when it
/// doesn't apply. Apply Preset is a submenu of the presets. The app says what each one does.
struct PhotoActionItems: View {
    var sections: [[PhotoAction]] = PhotoAction.menu
    let state: PhotoAction.State
    let presets: [Preset]
    let perform: (PhotoAction) -> Void
    let apply: (Preset) -> Void

    var body: some View {
        ForEach(Array(sections.enumerated()), id: \.offset) { index, section in
            if index > 0 { Divider() }
            ForEach(section, id: \.self) { action in
                if action == .applyPreset {
                    Menu(action.title(state), systemImage: action.symbol(state)) {
                        ForEach(presets) { preset in
                            Button(preset.displayName) { apply(preset) }
                        }
                    }
                    .disabled(!action.isEnabled(state))
                } else {
                    PhotoActionButton(action: action, state: state) { perform(action) }
                }
            }
        }
    }
}

/// One action as a button: its title, icon, key and hint, greyed when it doesn't apply.
struct PhotoActionButton: View {
    let action: PhotoAction
    let state: PhotoAction.State
    let perform: () -> Void

    var body: some View {
        let shortcut = action.shortcut.map(KeyboardShortcut.init)
        Button(role: action.isDestructive ? .destructive : nil) {
            // ⌘C, ⌘V, ⌘⌫ while a name is typed: the field's, not the photos'.
            if !TextKeys.handled(shortcut) { perform() }
        } label: {
            Label(action.title(state), systemImage: action.symbol(state))
        }
        .keyboardShortcut(shortcut)
        .disabled(!action.isEnabled(state))
        .help(action.hint(state).map { Text(verbatim: $0) } ?? Text(verbatim: ""))
    }
}

extension KeyboardShortcut {
    /// A `PhotoAction`'s ⌘ key.
    init(_ shortcut: PhotoAction.Shortcut) {
        let key: KeyEquivalent
        switch shortcut.key {
        case .character(let c): key = KeyEquivalent(c)
        case .delete: key = .delete
        }
        self.init(key, modifiers: shortcut.shift ? [.command, .shift] : .command)
    }
}
