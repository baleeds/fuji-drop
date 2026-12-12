import Foundation

/// Everything that can be done to photos in the Library, the same on the Mac and the iPhone: the
/// order of the one menu, each action's title, icon, key and hint, and the rule for when it
/// applies. The apps only draw it (a menu, a toolbar, a bar), so every screen on both offers the
/// same things in the same order. What doesn't apply is greyed, never hidden.
public enum PhotoAction: String, CaseIterable, Sendable {
    case edit, export
    case copyEdit, choosePaste, pasteEdit
    case applyAuto, applyPreset, newPreset
    case rename, makeMain, findOriginal
    case deleteVariant, deleteKeepers

    /// The menu, section by section (a divider between each).
    public static let menu: [[PhotoAction]] = [
        [.edit, .export],
        [.copyEdit, .choosePaste, .pasteEdit],
        [.applyAuto, .applyPreset, .newPreset],
        [.rename, .makeMain, .findOriginal],
        [.deleteVariant, .deleteKeepers],
    ]

    /// Apply Auto, Apply Preset ▸ and New Preset…: the Presets menu, and a section of the menu.
    public static let presets: [PhotoAction] = [.applyAuto, .applyPreset, .newPreset]

    /// What the actions would work on, and what's going on, for titles and availability.
    public struct State: Equatable, Sendable {
        /// How many keepers the actions work on (the selection, or what a menu was opened on).
        public var count: Int
        /// The one keeper's variant they work on, when `count` is 1.
        public var one: One?
        /// The editor is in (Edit reads Done).
        public var editing = false
        /// A copied edit is ready to paste (none still being read).
        public var canPaste = false
        /// The photo the copied edit is from, for the hint.
        public var clipName: String?
        /// A paste, preset, Auto or their undo is running.
        public var busy = false
        /// An export is running.
        public var exporting = false
        /// How many presets there are.
        public var presets = 0
        /// A photo's edit is being read for a new preset.
        public var readingPreset = false
        /// Every one is in the Keepers library. On the iPhone a keeper kept before the library
        /// is still read from Photos: it can be edited and deleted there, nothing else.
        public var inLibrary = true

        public struct One: Equatable, Sendable {
            public var variantName: String
            public var variants: Int
            public var isMain: Bool
            public var originalMissing: Bool

            public init(variantName: String, variants: Int, isMain: Bool, originalMissing: Bool) {
                (self.variantName, self.variants, self.isMain, self.originalMissing) = (variantName, variants, isMain, originalMissing)
            }
        }

        public init(count: Int, one: One? = nil) {
            self.count = count
            self.one = count == 1 ? one : nil
        }
    }

    /// Whether it can be done now.
    public func isEnabled(_ s: State) -> Bool {
        let some = s.count > 0
        if !s.inLibrary, ![.edit, .deleteKeepers].contains(self) { return false }
        switch self {
        case .edit: return some || s.editing
        case .export: return some && !s.exporting
        case .copyEdit: return some
        case .choosePaste, .pasteEdit: return some && s.canPaste && !s.busy
        case .applyAuto: return some && !s.busy
        case .applyPreset: return some && s.presets > 0 && !s.busy
        case .newPreset: return some && !s.readingPreset
        case .rename: return s.one != nil
        case .makeMain: return s.one.map { !$0.isMain } ?? false
        case .findOriginal: return s.one?.originalMissing ?? false
        case .deleteVariant: return (s.one?.variants ?? 0) > 1
        case .deleteKeepers: return some
        }
    }

    /// Its title, as the menu shows it now: "Paste Edit to 3", "Delete 3 Keepers…", "Done".
    public func title(_ s: State) -> String {
        switch self {
        case .edit: return s.editing ? "Done" : "Edit"
        case .export: return "Export…"
        case .copyEdit: return "Copy Edit"
        case .choosePaste: return "Choose What to Paste…"
        case .pasteEdit: return Self.counted("Paste Edit", s.count)
        case .applyAuto: return Self.counted("Apply Auto", s.count)
        case .applyPreset: return Self.counted("Apply Preset", s.count)
        case .newPreset: return "New Preset from This Photo…"
        case .rename: return "Rename…"
        case .makeMain: return "Make Main"
        case .findOriginal: return "Find Original…"
        case .deleteVariant:
            guard let one = s.one, one.variants > 1 else { return "Delete Variant…" }
            return "Delete Variant “\(one.variantName)”…"
        case .deleteKeepers: return s.count > 1 ? "Delete \(s.count) Keepers…" : "Delete Keeper…"
        }
    }

    /// "Paste Edit to 3": what a batch action reaches, when more than one.
    public static func counted(_ verb: String, _ count: Int) -> String {
        count > 1 ? "\(verb) to \(count)" : verb
    }

    /// Its SF Symbol.
    public func symbol(_ s: State) -> String {
        switch self {
        case .edit: return s.editing ? "checkmark" : "slider.horizontal.3"
        case .export: return "square.and.arrow.up"
        case .copyEdit: return "doc.on.doc"
        case .choosePaste: return "doc.on.clipboard"
        case .pasteEdit: return "clipboard"
        case .applyAuto: return "wand.and.stars"
        case .applyPreset: return "square.stack"
        case .newPreset: return "plus.square.on.square"
        case .rename: return "character.cursor.ibeam"
        case .makeMain: return "star"
        case .findOriginal: return "magnifyingglass"
        case .deleteVariant: return "square.slash"
        case .deleteKeepers: return "trash"
        }
    }

    public var isDestructive: Bool { self == .deleteKeepers }

    /// A key and whether ⇧ goes with ⌘ (the Mac's; a keyboard on the iPad too).
    public struct Shortcut: Equatable, Sendable {
        public enum Key: Equatable, Sendable { case character(Character), delete }
        public var key: Key
        public var shift = false
    }

    /// Its ⌘ key, if it has one.
    public var shortcut: Shortcut? {
        switch self {
        case .export: return Shortcut(key: .character("e"))
        case .copyEdit: return Shortcut(key: .character("c"))
        case .choosePaste: return Shortcut(key: .character("v"))
        case .pasteEdit: return Shortcut(key: .character("v"), shift: true)
        case .deleteKeepers: return Shortcut(key: .delete)
        default: return nil
        }
    }

    /// A line more about it, where the title isn't enough.
    public func hint(_ s: State) -> String? {
        switch self {
        case .choosePaste:
            return s.clipName.map { "Choose what to paste from \($0) first" } ?? "Copy an edit first"
        case .pasteEdit: return "Paste at once, with the last choices"
        case .applyAuto: return "Set each photo to its own Auto, as the editor's Auto button does. Undo takes it back."
        default: return nil
        }
    }
}
