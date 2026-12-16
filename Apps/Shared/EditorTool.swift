import LightsmithKit

/// The editors' tools, in the tool row's order (both apps; the Mac's ⌘1… follow it), Light (with
/// white balance) first: where an edit opens.
enum EditorTool: String, CaseIterable, Identifiable {
    case light = "Light", color = "Color", masks = "Masks", stock = "Stock", detail = "Detail", crop = "Crop", remove = "Remove"
    var id: String { rawValue }

    /// The tool an editor opens on: the row's first.
    static let opening = EditorTool.light

    /// Changes what's in the frame, not how it looks (docs/REMOVE-PLAN.md): after the tool row's
    /// divider, the panels of sliders before it.
    var changesFrame: Bool { self == .crop || self == .remove }

    /// The first tool after the divider: the row draws the divider before it.
    var startsFrameTools: Bool { self == Self.allCases.first(where: \.changesFrame) }

    /// The edit values this tool sets.
    var part: EditSettings.Part {
        switch self {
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
        case .masks: return "circle.dashed.inset.filled"
        case .detail: return "triangle.lefthalf.filled"
        case .crop: return "crop.rotate"
        case .remove: return "eraser"
        }
    }
}

/// How the Remove tool marks (docs/REMOVE-PLAN.md): an object Vision selects, or exactly what's
/// painted.
enum RemoveMarking: String, CaseIterable, Identifiable {
    case object = "Object", brush = "Brush"
    var id: String { rawValue }
}
