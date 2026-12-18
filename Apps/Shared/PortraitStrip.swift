import LightsmithKit
import SwiftUI

/// Portrait's row of people (docs/PER-PERSON-PLAN.md, The strip): All first, its square up to
/// four faces tiled, then each face shown, largest first, cropped from the edited picture. The
/// selected square has the accent border; a dot means the person has values of their own.
struct PortraitStrip: View {
    /// The edited picture the faces are cropped from, and whether a mask's tint is over it (then
    /// the last picture without one is kept).
    let picture: CGImage?
    let tinted: Bool
    /// The faces shown, in order (their indices in the masks' faces), with their squares in the
    /// finished picture (`EditSettings.shownFace`).
    let faces: [(index: Int, square: CGRect)]
    /// The faces whose people have values of their own.
    let dots: Set<Int>
    @Binding var selected: Int?
    var side: CGFloat = 40
    @State private var untinted: CGImage?

    var body: some View {
        let crops = crops(from: tinted ? untinted : picture)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                square(selected: selected == nil, dot: false, label: "All people") {
                    allSquare(faces.prefix(4).map { crops[$0.index] })
                } action: { selected = nil }
                ForEach(faces, id: \.index) { face in
                    square(selected: selected == face.index, dot: dots.contains(face.index), label: "Person \(face.index + 1)") {
                        crop(crops[face.index])
                    } action: { selected = face.index }
                }
            }
            .padding(2)
        }
        .onChange(of: picture.map(ObjectIdentifier.init), initial: true) { if !tinted { untinted = picture } }
        .onChange(of: tinted) { if !tinted { untinted = picture } }
    }

    private func crops(from source: CGImage?) -> [Int: CGImage] {
        guard let source else { return [:] }
        var out: [Int: CGImage] = [:]
        for face in faces { out[face.index] = Self.crop(source, face.square) }
        return out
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
                        Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(Color.black.opacity(0.5), lineWidth: 1))
                            .offset(x: 2, y: -2)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func crop(_ image: CGImage?) -> some View {
        if let image {
            Image(decorative: image, scale: 1).resizable().interpolation(.medium).aspectRatio(contentMode: .fill)
        } else {
            Rectangle().fill(Color.white.opacity(0.08))
        }
    }

    /// One face, or up to four tiled 2×2.
    @ViewBuilder private func allSquare(_ crops: [CGImage?]) -> some View {
        if crops.count <= 1 {
            ZStack {
                crop(crops.first ?? nil)
                Image(systemName: "person.2.fill").font(.caption).foregroundStyle(.white).shadow(radius: 2)
            }
        } else {
            let half = side / 2
            VStack(spacing: 0) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<2, id: \.self) { column in
                            let i = row * 2 + column
                            crop(i < crops.count ? crops[i] : nil).frame(width: half, height: half).clipped()
                        }
                    }
                }
            }
        }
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
