import LightsmithKit
import SwiftUI
import UIKit

// The import and culling flow lives in LightsmithKit (`CullingModel`, shared with the Mac).
// This file is the iPhone's side of it: where photos go, the phone's limits, and UIKit
// images for the views.

extension CullingModel {
    /// The iPhone's model: keeps into the Lightsmith Library, picks in culling's own database
    /// (`DatabaseCullingStore`), and the phone's limits.
    static func iPhone() -> CullingModel {
        CullingModel(destination: LibraryKeepDestination(),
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
