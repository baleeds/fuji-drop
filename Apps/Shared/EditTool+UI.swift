import LightsmithKit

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

extension EditSettings.Group {
    /// The symbol for the section: its tool's, where it has one.
    var systemImage: String {
        switch self {
        case .light: return EditTool.light.systemImage
        case .whiteBalance: return "thermometer.medium"
        case .colour: return EditTool.color.systemImage
        case .look: return EditTool.stock.systemImage
        case .detail: return EditTool.detail.systemImage
        case .geometry: return EditTool.crop.systemImage
        case .faces: return EditTool.portrait.systemImage
        case .regions: return EditTool.masks.systemImage
        }
    }
}

/// How the Remove tool marks (docs/REMOVE-PLAN.md): an object Vision selects, or exactly what's
/// painted.
enum RemoveMarking: String, CaseIterable, Identifiable {
    case object = "Object", brush = "Brush"
    var id: String { rawValue }
}
