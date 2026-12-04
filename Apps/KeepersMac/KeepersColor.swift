import SwiftUI

extension Color {
    /// The iPhone app's green (AccentColor in the asset catalog, the same values). Used in place
    /// of `Color.accentColor`, which on the Mac follows the system's accent colour instead.
    static let keepers = Color("AccentColor")
}
