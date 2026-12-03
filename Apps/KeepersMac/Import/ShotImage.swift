import FujiDropKit
import SwiftUI

/// A card shot's picture: its embedded preview (~1920 px, from the RAF), through
/// `ImagePipeline`, with the thumbnail shown meanwhile.
struct ShotImage: View {
    let shot: CullingModel.Shot?
    let pixels: Int
    var contentMode: ContentMode = .fit
    @State private var image: CGImage?

    var body: some View {
        Rectangle().fill(contentMode == .fit ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary))
            .overlay {
                if let picture = image ?? shot?.thumbnail {
                    Image(decorative: picture, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                }
            }
            .clipped()
            .task(id: shot.map { "\($0.key)|\($0.previewURL?.path ?? "")@\(pixels)" }) {
                image = nil
                guard let shot, let url = shot.previewURL else { return }
                image = await ShotImage.load(url, key: shot.key, pixels: pixels)
            }
    }

    /// The preview at `pixels` on its long side (shared with Faces' crops).
    static func load(_ url: URL, key: String, pixels: Int) async -> CGImage? {
        await ImagePipeline.shared.file(url, key: "card:\(key)", pixels: pixels)
    }
}

/// One face of a frame, cropped from its preview (Faces): a closed-eye face gets an orange
/// outline.
struct FaceCrop: View {
    let shot: CullingModel.Shot?
    let face: FaceBox?
    @State private var image: CGImage?

    var body: some View {
        RoundedRectangle(cornerRadius: 6).fill(.quaternary)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                if face?.eyesClosed(below: BestShot.FlawThresholds().eyesClosed) == true {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(.orange, lineWidth: 2)
                }
            }
            .task(id: shot.map { "\($0.key)|\(String(describing: face?.rect))" }) {
                image = nil
                guard let shot, let face, let url = shot.previewURL,
                      let full = await ShotImage.load(url, key: shot.key, pixels: 1920) else { return }
                image = Self.crop(full, to: face.rect)
            }
    }

    /// The face's box, widened by half on each side and squared, in the image's pixels.
    static func crop(_ image: CGImage, to rect: CGRect) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let side = max(rect.width * w, rect.height * h) * 1.6
        let center = CGPoint(x: rect.midX * w, y: rect.midY * h)
        let box = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        return box.isEmpty ? nil : image.cropping(to: box.integral)
    }
}
