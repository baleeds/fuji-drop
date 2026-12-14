import LightsmithKit
import SwiftUI

/// A library variant's preview. Loads again when its version changes (the variant changed, or
/// the file arrived), keeping the last picture meanwhile.
struct PreviewImage: View {
    let entry: LibraryListing.VariantEntry?
    let pixels: Int
    var contentMode: ContentMode = .fill

    var body: some View {
        PipelineImage(url: entry?.previewURL, key: Self.key(entry), pixels: pixels,
                      contentMode: contentMode, subject: entry?.id.uuidString ?? "")
    }

    static func key(_ entry: LibraryListing.VariantEntry?) -> String { "library:\(entry?.previewVersion ?? "")" }

    /// Decodes `entry`'s preview ahead, so it shows at once when paged to.
    static func preload(_ entry: LibraryListing.VariantEntry?, pixels: Int) async {
        guard let entry else { return }
        _ = await ImagePipeline.shared.file(entry.previewURL, key: key(entry), pixels: pixels, priority: .nearby)
    }
}
