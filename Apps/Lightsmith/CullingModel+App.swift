import LightsmithKit
import SwiftUI
import UIKit

// The import and culling flow lives in LightsmithKit (`CullingModel`, shared with the Mac).
// This file is the iPhone's side of it: where keepers go, the phone's limits, and UIKit
// images for the views.

extension CullingModel {
    /// The iPhone's model: keeps into the Lightsmith Library, picks in UserDefaults (the same keys as
    /// always), and the phone's limits.
    static func iPhone() -> CullingModel {
        CullingModel(destination: LibraryKeepDestination(),
                     store: UserDefaultsCullingStore(),
                     configuration: ImportConfiguration(daySamples: DayCollageLayout.samples))
    }

    func selectionState(_ id: String) -> SelectionCircle.Kind {
        isSaved(id) ? .saved : isSelected(id) ? .selected : .unselected
    }
}

extension CullingModel.Shot {
    /// The thumbnail for UIKit and SwiftUI views (the same pixels, no decode).
    var thumbnailImage: UIImage? { thumbnail.map { UIImage(cgImage: $0) } }
}
