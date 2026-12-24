import LightsmithKit
import SwiftUI

/// Portrait's row of people (docs/PER-PERSON-PLAN.md, The strip): All first, its square up to
/// four faces tiled, then each face shown, largest first, cropped from the edited picture. The
/// selected square has the accent border; a dot means the person has values of their own, and
/// their menu (long press, right click) resets them.
struct PortraitStrip: View, Equatable {
    /// The edited picture the faces are cropped from, and whether to keep the crops as they are
    /// (a mask's tint over the picture, a slider dragging: they follow it once it settles).
    let picture: CGImage?
    let hold: Bool
    /// The faces shown (`EditSettings.portraitFaces`).
    let faces: [PortraitFace]
    /// The selected face's index (nil: All), and what a tap selects.
    let selected: Int?
    let select: (Int?) -> Void
    /// The menu's Reset (long press, right click) for a face with values of its own.
    let reset: (Int) -> Void
    var side: CGFloat = 40
    @State private var crops: [Int: CGImage] = [:]

    /// Redrawn only for what it shows (not each edit the panel redraws for).
    static func == (a: Self, b: Self) -> Bool {
        (a.hold && b.hold || a.picture === b.picture) && a.hold == b.hold && a.faces == b.faces && a.selected == b.selected && a.side == b.side
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                square(selected: selected == nil, dot: false, label: "All people") {
                    FaceTiles(crops: faces.prefix(4).map { crops[$0.index] }, side: side, allMark: true)
                } action: { select(nil) }
                ForEach(faces, id: \.index) { face in
                    square(selected: selected == face.index, dot: face.hasOverrides, label: "Person \(face.index + 1)") {
                        FaceTiles(crops: [crops[face.index]], side: side)
                    } action: { select(face.index) }
                    .contextMenu {
                        Button("Reset Person \(face.index + 1)", systemImage: "arrow.counterclockwise") { reset(face.index) }
                            .disabled(!face.hasOverrides)
                    }
                }
            }
            .padding(4)
        }
        .onChange(of: CropKey(picture: picture.map(ObjectIdentifier.init), hold: hold, squares: faces.map(\.square)), initial: true) {
            guard !hold, let picture else { return }
            crops = Dictionary(uniqueKeysWithValues: faces.compactMap { f in Self.crop(picture, f.square).map { (f.index, $0) } })
        }
    }

    /// What the crops are made from: made again when it changes, unless held.
    private struct CropKey: Equatable {
        let picture: ObjectIdentifier?
        let hold: Bool
        let squares: [CGRect]
    }

    private func square<Content: View>(selected: Bool, dot: Bool, label: String, @ViewBuilder _ content: () -> Content,
                                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            content()
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.15), lineWidth: selected ? 2 : 1))
                .overlay(alignment: .topTrailing) {
                    if dot {
                        let d = (side * 0.22).rounded()
                        Circle().fill(Color.accentColor).frame(width: d, height: d)
                            .overlay(Circle().strokeBorder(Color.black.opacity(0.6), lineWidth: 1.5))
                            .offset(x: d / 4, y: -d / 4)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The most a face is zoomed to: 200 %, twice `full`.
    static let faceZoomLimit: CGFloat = 2

    /// The fit-to-face zoom both editors use: what fits `square` (normalized in the picture) in a
    /// `view`, over a picture `fitted` in it, between fit (1) and 200 % (`full` is 100 %).
    static func zoom(toFit square: CGRect, fitted: CGSize, view: CGSize, full: CGFloat) -> CGFloat {
        let k = min(view.width / max(square.width * fitted.width, 1), view.height / max(square.height * fitted.height, 1))
        return min(max(k, 1), max(full * faceZoomLimit, 1))
    }

    /// A square of `image` round `rect` (normalized, top-left origin): its longer side, inside the
    /// picture.
    static func crop(_ image: CGImage, _ rect: CGRect) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let side = min(max(rect.width * w, rect.height * h), w, h)
        guard side >= 1 else { return nil }
        let x = min(max(rect.midX * w - side / 2, 0), w - side), y = min(max(rect.midY * h - side / 2, 0), h - side)
        return image.cropping(to: CGRect(x: x, y: y, width: side, height: side).integral)
    }
}

/// One face's crop, or up to four tiled (All's: two halves, one tall and two small, or 2×2): Portrait's strip and the faces on Claude's
/// proposal cards.
struct FaceTiles: View {
    let crops: [CGImage?]
    let side: CGFloat
    /// All's people mark over a single face.
    var allMark = false

    var body: some View {
        if crops.count <= 1 {
            ZStack {
                face(crops.first ?? nil)
                if allMark { Image(systemName: "person.2.fill").font(.caption).foregroundStyle(.white).shadow(radius: 2) }
            }
        } else {
            // No empty tiles: two side by side, three as one tall and two stacked, four 2×2.
            let half = side / 2
            HStack(spacing: 0) {
                switch crops.count {
                case 2:
                    tile(crops[0], width: half, height: side)
                    tile(crops[1], width: half, height: side)
                case 3:
                    tile(crops[0], width: half, height: side)
                    VStack(spacing: 0) {
                        tile(crops[1], width: half, height: half)
                        tile(crops[2], width: half, height: half)
                    }
                default:
                    VStack(spacing: 0) {
                        tile(crops[0], width: half, height: half)
                        tile(crops[2], width: half, height: half)
                    }
                    VStack(spacing: 0) {
                        tile(crops[1], width: half, height: half)
                        tile(crops[3], width: half, height: half)
                    }
                }
            }
        }
    }

    private func tile(_ image: CGImage?, width: CGFloat, height: CGFloat) -> some View {
        face(image).frame(width: width, height: height).clipped()
    }

    @ViewBuilder private func face(_ image: CGImage?) -> some View {
        if let image {
            Image(decorative: image, scale: 1).resizable().interpolation(.medium).aspectRatio(contentMode: .fill)
        } else {
            Rectangle().fill(Color.white.opacity(0.08))
        }
    }
}
