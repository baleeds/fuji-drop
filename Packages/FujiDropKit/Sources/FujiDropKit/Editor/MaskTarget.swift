import CoreImage
import Foundation

/// What the Masks tool adjusts: People (the person, their skin and faces), or one region.
/// Shared by both apps' editors, with Show Mask's tint (`tint`).
public enum MaskTarget: String, CaseIterable, Identifiable, Sendable {
    case people = "People", subject = "Subject", background = "Background"
    case sky = "Sky", mountains = "Mountains", greenery = "Greenery", flowers = "Flowers", water = "Water"
    case buildings = "Buildings", walls = "Walls", windows = "Windows", ground = "Ground"
    case vehicles = "Vehicles", animals = "Animals"
    public var id: String { rawValue }

    public var regions: [MaskRegion] {
        switch self {
        case .people: return [.person, .skin]
        case .subject: return [.subject]
        case .background: return [.background]
        case .sky: return [.sky]
        case .mountains: return [.mountains]
        case .greenery: return [.greenery]
        case .water: return [.water]
        case .buildings: return [.buildings]
        case .ground: return [.ground]
        case .flowers: return [.flowers]
        case .walls: return [.walls]
        case .windows: return [.windows]
        case .vehicles: return [.vehicles]
        case .animals: return [.animals]
        }
    }

    /// The SF Symbol for the target's chip.
    public var systemImage: String {
        switch self {
        case .people: return "person.2"
        case .subject: return "viewfinder"
        case .background: return "person.and.background.dotted"
        case .sky: return "cloud.sun"
        case .mountains: return "mountain.2"
        case .greenery: return "leaf"
        case .water: return "drop"
        case .buildings: return "building.2"
        case .ground: return "road.lanes"
        case .flowers: return "camera.macro"
        case .walls: return "square.split.bottomrightquarter"
        case .windows: return "window.casement"
        case .vehicles: return "car"
        case .animals: return "pawprint"
        }
    }

    /// Show Mask: everything outside the target's masks dimmed, so what it covers stands out
    /// whatever its colour; each region's mask tinted over that, straight over the picture
    /// before geometry. People adds each face's parts on top.
    public func tint(_ masks: EditMasks, guide: CIImage) -> CIImage? {
        let found = EditRenderer.maskImages(regions, masks: masks, guide: guide)
        let extent = guide.extent
        var layers = found.map { region, mask -> CIImage in
            let c = region.tint
            return EditRenderer.maskOverlay(mask, red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        }
        // People can have faces with no person or skin mask: their parts still show (undimmed).
        if self == .people, let faces = masks.faces?.overlay(over: extent) { layers.append(faces) }
        var below: CIImage?
        if let first = found.first?.1 {
            let union = found.dropFirst().reduce(first) {
                $0.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $1.1])
            }
            .composited(over: CIImage(color: .black).cropped(to: extent))
            // Black at `outsideDim` where the masks are empty, clear where they're full.
            below = EditRenderer.maskOverlay(union.applyingFilter("CIColorInvert"), red: 0, green: 0, blue: 0,
                                             alpha: Self.outsideDim).cropped(to: extent)
        }
        return layers.reduce(below) { below, layer in below.map { layer.composited(over: $0) } ?? layer }
    }

    /// How dark Show Mask makes the picture outside the mask.
    public static let outsideDim = 0.6
}

extension MaskRegion {
    /// Show Mask colour: saturated, and far from what the region usually holds, so it shows
    /// against it (greenery magenta, sky and water orange, ground and buildings cyan). People
    /// are yellow with their skin blue, so the two read apart.
    public var tint: (red: Double, green: Double, blue: Double, alpha: Double) {
        switch self {
        case .person: return (1, 0.85, 0.1, 0.5)
        case .skin: return (0.25, 0.5, 1, 0.55)
        case .subject: return (1, 0.25, 0.4, 0.5)
        case .background: return (0.25, 0.55, 1, 0.5)
        case .sky: return (1, 0.5, 0.05, 0.55)
        case .mountains: return (1, 0.85, 0.1, 0.5)
        case .greenery: return (1, 0.15, 0.75, 0.55)
        case .flowers: return (0.15, 1, 0.45, 0.5)
        case .water: return (1, 0.45, 0.05, 0.55)
        case .buildings: return (0.1, 0.9, 1, 0.5)
        case .walls: return (0.35, 0.45, 1, 0.55)
        case .windows: return (1, 0.25, 0.25, 0.55)
        case .ground: return (0.1, 0.85, 1, 0.5)
        case .vehicles: return (0.65, 1, 0.1, 0.5)
        case .animals: return (1, 0.2, 0.9, 0.5)
        }
    }
}
