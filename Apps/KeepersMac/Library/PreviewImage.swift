import FujiDropKit
import SwiftUI

/// A library preview, decoded through `ImagePipeline` at `pixels` on its long side. Loads again
/// when its version changes (the variant changed, or the file arrived).
struct PreviewImage: View {
    let entry: LibraryListing.VariantEntry?
    let pixels: Int
    var contentMode: ContentMode = .fill
    @State private var image: CGImage?
    @State private var loadedVersion: String?

    var body: some View {
        // The picture is an overlay, so the view is always exactly the size it's offered:
        // a decoded picture never changes the layout around it.
        Rectangle().fill(contentMode == .fit ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary))
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                }
            }
            .clipped()
        .task(id: entry.map { "\($0.previewVersion)@\(pixels)" }) {
            guard let entry else { image = nil; return }
            // Keep the last picture while the new one decodes (a variant changed), unless it's another keeper.
            if loadedVersion.map({ !$0.hasPrefix(entry.id.uuidString) }) ?? true { image = nil }
            let loaded = await ImagePipeline.shared.file(entry.previewURL, key: "library:\(entry.previewVersion)", pixels: pixels)
            guard !Task.isCancelled else { return }
            image = loaded
            loadedVersion = entry.previewVersion
        }
    }
}
