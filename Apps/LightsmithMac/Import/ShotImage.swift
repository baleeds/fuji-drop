import LightsmithKit
import SwiftUI

/// A card shot's picture: its embedded preview (~1920 px, from the RAF), with the thumbnail
/// shown meanwhile.
struct ShotImage: View {
    let shot: CullingModel.Shot?
    let pixels: Int
    var contentMode: ContentMode = .fit

    var body: some View {
        PipelineImage(url: shot?.previewURL, key: shot.map { Self.key($0) } ?? "", pixels: pixels,
                      contentMode: contentMode, subject: shot?.key ?? "", placeholder: shot?.thumbnail)
    }

    static func key(_ shot: CullingModel.Shot) -> String { "card:\(shot.key)" }
}

/// A card shot small (strips, lists, collages): its thumbnail, already decoded when its
/// preview was read (512 px on the Mac), so scrolling never decodes. Filled to its frame.
struct ShotThumbnail: View, Equatable {
    let thumbnail: CGImage?

    var body: some View {
        Rectangle().fill(.quaternary)
            .overlay {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .clipped()
    }

    static func == (a: Self, b: Self) -> Bool { a.thumbnail === b.thumbnail }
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
                if face?.eyesClosed() == true {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(.orange, lineWidth: 2)
                }
            }
            .task(id: shot.map { "\($0.key)|\(String(describing: face?.rect))" }) {
                image = nil
                // 800 px is plenty for a face in a 132-point cell, and the decode is shared by
                // every face of the frame (the pipeline caches it).
                guard let shot, let face, let url = shot.previewURL,
                      let preview = await ImagePipeline.shared.file(url, key: ShotImage.key(shot), pixels: 800) else { return }
                let box = face.cropRect(width: preview.width, height: preview.height)
                image = box.isEmpty ? nil : preview.cropping(to: box)
            }
    }
}
