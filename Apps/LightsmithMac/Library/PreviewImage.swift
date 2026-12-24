import LightsmithKit
import SwiftUI

/// A library variant's preview at `pixels` on its long side: the small one for a tile; for
/// anything bigger, the small one at once and then the full one (`LightsmithLibrary.picture`).
/// Loads again when its version changes (the variant changed, or the file arrived), keeping the
/// last picture meanwhile.
struct PreviewImage: View {
    let entry: LibraryListing.VariantEntry?
    let pixels: Int
    var contentMode: ContentMode = .fill

    var body: some View {
        if pixels <= PreviewTiers.smallPixels {
            PipelineImage(url: entry?.previewURL, key: LightsmithLibrary.pictureKey(entry?.previewVersion ?? "", full: false),
                          pixels: pixels, contentMode: contentMode, subject: entry?.id.uuidString ?? "")
        } else {
            LargePreview(entry: entry, pixels: pixels, contentMode: contentMode)
        }
    }

    /// Decodes `entry`'s picture ahead, so it shows at once when paged to.
    static func preload(_ entry: LibraryListing.VariantEntry?, pixels: Int) async {
        guard let entry, let library = LibrarySession.shared.library else { return }
        await library.picture(of: entry.ref, version: entry.previewVersion, pixels: pixels, priority: .nearby) { _ in }
    }
}

/// `PreviewImage` bigger than the small preview. Exactly the size it's offered (the picture is
/// an overlay), so a decoded picture never changes the layout around it.
private struct LargePreview: View {
    let entry: LibraryListing.VariantEntry?
    let pixels: Int
    let contentMode: ContentMode
    @State private var image: CGImage?
    @State private var shownSubject: UUID?
    /// The version `image` is of: a smaller picture of it never replaces a sharper one.
    @State private var shownVersion: String?

    var body: some View {
        let version = entry?.previewVersion ?? ""
        Rectangle().fill(contentMode == .fit ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary))
            .overlay {
                if let picture = image ?? LightsmithLibrary.cachedPicture(version: version, pixels: pixels) {
                    Image(decorative: picture, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                }
            }
            .clipped()
            .task(id: "\(version)@\(pixels)") {
                if shownSubject != entry?.id { image = nil }
                guard let entry, let library = LibrarySession.shared.library else { return }
                await library.picture(of: entry.ref, version: version, pixels: pixels) { picture in
                    guard !Task.isCancelled else { return }
                    if shownVersion == version, let image, image.width > picture.width { return }
                    image = picture
                    shownSubject = entry.id
                    shownVersion = version
                }
            }
    }
}
