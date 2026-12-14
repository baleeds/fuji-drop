import LightsmithKit
import Foundation

extension CullingModel {
    /// The Mac's culling: keeps into the library, picks in UserDefaults, the Mac's limits (the
    /// open day copied ahead, bigger thumbnails, more Vision at once), and compare's full-size
    /// renders reused when keeping.
    static let mac = CullingModel(destination: LibraryKeepDestination(), store: UserDefaultsCullingStore(),
                                  configuration: .mac)
}
