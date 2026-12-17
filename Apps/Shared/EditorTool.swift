import LightsmithKit

/// The editors' tools, in the tool row's order (both apps; the Mac's ⌘1… follow it), Light (with
/// white balance) first: where an edit opens. Crop and Remove are tool modes (docs/PORTRAIT-PLAN.md
/// › Crop and Remove as tool modes), not tabs: the Mac's toolbar starts them, the iPhone's Tools.
enum EditorTool: String, CaseIterable, Identifiable {
    case light = "Light", color = "Color", portrait = "Portrait", masks = "Masks", stock = "Stock", detail = "Detail"
    case crop = "Crop", remove = "Remove"
    var id: String { rawValue }

    /// The tool an editor opens on: the row's first.
    static let opening = EditorTool.light

    /// Changes what's in the frame, not how it looks (docs/REMOVE-PLAN.md): a tool mode, not a tab.
    var changesFrame: Bool { self == .crop || self == .remove }

    /// The tabs (both apps): all but Crop and Remove (Portrait only when the photo has people).
    static let panels = allCases.filter { !$0.changesFrame }
    /// The tool modes: the Mac's toolbar buttons, the iPhone's Tools sheet.
    static let modes = allCases.filter(\.changesFrame)

    /// Whether the edit's values for this tool differ from a new edit's (`fresh`): its tab's dot.
    /// Masks counts its listed masks only; Portrait, its Person, Skin and Face Enhance.
    func isAdjusted(_ s: EditSettings, fresh: EditSettings) -> Bool {
        switch self {
        case .masks: return s.listedMaskItems.contains { s.isAdjusted($0) }
        case .portrait: return s.usesPortrait
        default: return s.differs(in: part, from: fresh)
        }
    }

    /// The edit values this tool sets. Portrait's (the person and skin layers, Face Enhance) are
    /// part of the masks'.
    var part: EditSettings.Part {
        switch self {
        case .portrait: return .masks
        case .stock: return .stock
        case .light: return .light
        case .color: return .color
        case .masks: return .masks
        case .detail: return .detail
        case .crop: return .geometry
        case .remove: return .removals
        }
    }

    var systemImage: String {
        switch self {
        case .stock: return "film"
        case .light: return "sun.max"
        case .color: return "paintpalette"
        case .portrait: return "person.crop.circle"
        case .masks: return "circle.dashed.inset.filled"
        case .detail: return "triangle.lefthalf.filled"
        case .crop: return "crop.rotate"
        case .remove: return "eraser"
        }
    }
}

/// A mask's Color Tools' pages (docs/PORTRAIT-PLAN.md): its colour editor's ranges, and its four
/// wheels (Offset, Shadows, Midtones, Highlights).
enum MaskColorPage: String, CaseIterable, Identifiable {
    case ranges = "Ranges", wheels = "Wheels"
    var id: String { rawValue }

    /// Whether the mask has edits on this page (its tab's dot).
    func isAdjusted(_ a: EditSettings.MaskAdjustments) -> Bool { self == .ranges ? a.usesRanges : a.usesWheels }
}

/// How the Remove tool marks (docs/REMOVE-PLAN.md): an object Vision selects, or exactly what's
/// painted.
enum RemoveMarking: String, CaseIterable, Identifiable {
    case object = "Object", brush = "Brush"
    var id: String { rawValue }
}
