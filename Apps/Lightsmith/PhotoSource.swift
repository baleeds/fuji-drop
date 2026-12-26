import LightsmithKit
import SwiftUI
import UIKit

/// Where a photo's picture comes from, for tiles, strips and the pagers on both sides: a card
/// shot (its thumbnail at once, then its 1920 px preview), or a photo (its library preview).
enum PhotoSource {
    case shot(CullingModel.Shot)
    case libraryPhoto(LibraryPicture)

    /// Changes when the picture does: keys decoded images and reloads.
    var versionKey: String {
        switch self {
        // Not the thumbnail: it's the quick image, read afresh each time, and arriving after the
        // sharp preview mustn't throw that away.
        case .shot(let shot): return "\(shot.id)|\(shot.previewURL?.path ?? "")"
        case .libraryPhoto(let picture): return picture.version
        }
    }

    /// Something to show straight away (a card shot's small thumbnail).
    var quickImage: UIImage? {
        if case .shot(let shot) = self { return shot.thumbnailImage }
        return nil
    }

    /// Delivers the picture at about `pixels` on its long side, possibly twice (a quick one,
    /// then a sharp one). `.nearby`: fetched ahead for a pager.
    @MainActor
    func load(pixels: Int, priority: ImagePipeline.Priority = .visible, deliver: @escaping @MainActor (UIImage) -> Void) async {
        switch self {
        case .shot(let shot):
            // Previews are 1920 px; under the thumbnail's size, the thumbnail does.
            guard let url = shot.previewURL, pixels > 360,
                  let image = await PreviewImageLoader.shared.load(url: url, maxPixelSize: min(pixels, 1920),
                                                                   priority: priority) else { return }
            deliver(image)
        case .libraryPhoto(let picture):
            if let image = await LibraryImageLoader.load(picture, pixels: pixels, priority: priority) { deliver(image) }
        }
    }
}

extension PhotoSource {
    /// A viewer's page (`PhotoPager`'s load): the quick image first, then the picture fitted to
    /// the screen.
    @MainActor
    func loadPage(pixels: Int, priority: ImagePipeline.Priority, deliver: @escaping @MainActor (UIImage) -> Void) async {
        if priority == .visible, let quick = quickImage { deliver(quick) }
        if case .libraryPhoto(let picture) = self {
            await LibraryImageLoader.loadFull(picture, pixels: pixels, priority: priority, deliver: deliver)
        } else {
            await load(pixels: pixels, priority: priority, deliver: deliver)
        }
    }
}

/// A photo filling its frame (cropped), from any `PhotoSource`, sized for the frame: the quick
/// image at once, then a sharp one. `failed`: shows a warning instead when there's nothing.
/// `fill: false`: the whole photo, fitted inside the frame.
struct PhotoTile: View {
    let source: PhotoSource?
    var failed = false
    var fill = true
    @Environment(\.displayScale) private var displayScale
    /// The image and which picture it is, so a reused view never shows another photo.
    @State private var loaded: (key: String, image: UIImage)?

    var body: some View {
        GeometryReader { geo in
            let pixels = PreviewImageLoader.bucket(Int(max(geo.size.width, geo.size.height) * displayScale))
            let key = source?.versionKey
            ZStack {
                Rectangle().fill(Color.tilePlaceholder)
                if let image = (loaded?.key == key ? loaded?.image : nil) ?? source?.quickImage {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: fill ? .fill : .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else if failed {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Preview failed")
                }
            }
            .task(id: "\(key ?? "")@\(pixels)") {
                guard let source, let key else { return }
                await source.load(pixels: pixels) { loaded = (key, $0) }
            }
        }
    }
}

/// A card shot's tile (import feeds and strips).
struct PreviewImage: View {
    let shot: CullingModel.Shot?

    var body: some View {
        PhotoTile(source: shot.map(PhotoSource.shot), failed: shot?.error != nil)
            .dimmedIfMergeMissing(shot)
    }
}

/// A photo's tile (Library feeds and strips).
struct LibraryPhotoImage: View {
    let picture: LibraryPicture?
    var fill = true

    var body: some View {
        PhotoTile(source: picture.map(PhotoSource.libraryPhoto), fill: fill)
    }
}
