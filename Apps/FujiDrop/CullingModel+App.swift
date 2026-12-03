import FujiDropKit
import SwiftUI
import UIKit

// The import and culling flow lives in FujiDropKit (`CullingModel`, shared with the Mac).
// This file is the iPhone's side of it: where keepers go, the phone's limits, and UIKit
// images for the views.

extension CullingModel {
    /// The iPhone's model: keepers saved to Photos, picks in UserDefaults (the same keys as
    /// always), the phone's limits, and compare's full-size decodes reused when saving.
    static func iPhone() -> CullingModel {
        CullingModel(destination: PhotosKeepDestination(),
                     store: UserDefaultsCullingStore(),
                     configuration: ImportConfiguration(daySamples: DayCollageLayout.samples),
                     cachedFullResolution: { PreviewImageLoader.shared.cachedFullResolution(raw: $0)?.cgImage })
    }

    func selectionState(_ id: String) -> SelectionCircle.Kind {
        isSaved(id) ? .saved : isSelected(id) ? .selected : .unselected
    }
}

extension CullingModel.Shot {
    /// The thumbnail for UIKit and SwiftUI views (the same pixels, no decode).
    var thumbnailImage: UIImage? { thumbnail.map { UIImage(cgImage: $0) } }
}

/// Keeps go to Photos as one RAW+JPEG asset (`PhotoSaver.savePair`), with the RAW as the
/// editing base. The library work replaces this with its folder.
struct PhotosKeepDestination: KeepDestination {
    var name: String { "Photos" }

    func keep(jpeg: URL, raw: URL, creationDate: Date?) async throws -> String {
        try await PhotoSaver.savePair(jpeg: jpeg, raw: raw, creationDate: creationDate)
    }

    func remove(id: String) async -> Bool {
        await PhotoSaver.delete(assetID: id)
    }

    func isAccessDenied(_ error: Error) -> Bool {
        if case PhotoSaver.SaveError.notAuthorized = error { return true }
        return false
    }
}
