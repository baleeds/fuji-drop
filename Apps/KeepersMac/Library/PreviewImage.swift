import FujiDropKit
import SwiftUI

/// A library variant's preview. Loads again when its version changes (the variant changed, or
/// the file arrived), keeping the last picture meanwhile.
struct PreviewImage: View {
    let entry: LibraryListing.VariantEntry?
    let pixels: Int
    var contentMode: ContentMode = .fill

    var body: some View {
        PipelineImage(url: entry?.previewURL, key: "library:\(entry?.previewVersion ?? "")", pixels: pixels,
                      contentMode: contentMode, subject: entry?.id.uuidString ?? "")
    }
}
