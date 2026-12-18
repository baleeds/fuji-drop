import LightsmithKit

/// The editors' tools (the kit's `EditTool`, docs/EDIT-RULES-PLAN.md).
typealias EditorTool = EditTool

extension EditTool {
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
