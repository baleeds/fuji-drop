import LightsmithKit

/// The editors' tools, in the tool row's order (both apps; the Mac's ⌘1… follow it), Light (with
/// white balance) first: where an edit opens. Portrait (docs/PORTRAIT-PLAN.md) is the Mac's
/// until milestone 3; the iPhone leaves it out (`onPhone`).
enum EditorTool: String, CaseIterable, Identifiable {
    case light = "Light", color = "Color", portrait = "Portrait", masks = "Masks", stock = "Stock", detail = "Detail"
    case crop = "Crop", remove = "Remove"
    var id: String { rawValue }

    /// The tool an editor opens on: the row's first.
    static let opening = EditorTool.light

    /// Changes what's in the frame, not how it looks (docs/REMOVE-PLAN.md): after the tool row's
    /// divider, the panels of sliders before it.
    var changesFrame: Bool { self == .crop || self == .remove }

    /// The iPhone's tool row: all but Portrait, until milestone 3.
    static let onPhone = allCases.filter { $0 != .portrait }
    /// The Mac's tabs: all but Crop and Remove, its toolbar's modes (Portrait only when the photo
    /// has people).
    static let onMac = allCases.filter { !$0.changesFrame }

    /// The first tool after the divider: the row draws the divider before it.
    var startsFrameTools: Bool { self == Self.allCases.first(where: \.changesFrame) }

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

/// How the Remove tool marks (docs/REMOVE-PLAN.md): an object Vision selects, or exactly what's
/// painted.
enum RemoveMarking: String, CaseIterable, Identifiable {
    case object = "Object", brush = "Brush"
    var id: String { rawValue }
}
