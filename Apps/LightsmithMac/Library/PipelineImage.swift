import LightsmithKit
import SwiftUI

/// An image file decoded through `ImagePipeline` at `pixels` on its long side. It's always
/// exactly the size it's offered (the picture is an overlay), so a decoded picture never
/// changes the layout around it. While a new version of the same `subject` decodes, the last
/// picture stays; until there's any, `placeholder` shows. A picture already decoded shows in
/// the first frame (`cachedFile`), with no blank one while the pipeline answers.
struct PipelineImage: View {
    let url: URL?
    /// The pipeline's cache key: changes whenever the picture does.
    let key: String
    let pixels: Int
    var contentMode: ContentMode = .fill
    /// What the picture is of (a variant, a shot).
    var subject = ""
    var placeholder: CGImage?
    @State private var image: CGImage?
    @State private var shownSubject: String?

    var body: some View {
        Rectangle().fill(contentMode == .fit ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary))
            .overlay {
                if let picture = ImagePipeline.shared.cachedFile(key: key, pixels: pixels) ?? image ?? placeholder {
                    Image(decorative: picture, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                }
            }
            .clipped()
            .task(id: "\(key)@\(pixels)|\(url?.path ?? "")") {
                if shownSubject != subject { image = nil }
                guard let url else { image = nil; return }
                let loaded = await ImagePipeline.shared.file(url, key: key, pixels: pixels)
                guard !Task.isCancelled else { return }
                image = loaded
                shownSubject = subject
            }
    }
}
