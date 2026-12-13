import AppKit
import SwiftUI

extension Color {
    /// The iPhone app's green (AccentColor in the asset catalog, the same values). Used in place
    /// of `Color.accentColor`, which on the Mac follows the system's accent colour instead.
    static let lightsmith = Color("AccentColor")
}

/// The app's own greys, the dark system ones' values, fixed: the system's take the wallpaper's
/// tint (System Settings › Appearance › Allow wallpaper tinting in windows), which throws judging
/// colour. Translucent things over them (the sidebar's and toolbar's glass, materials) then have
/// only neutral behind them.
enum Neutral {
    /// The window, and what's behind the sidebar and the library.
    static let window = Color(.sRGB, white: 0.118)
    static let nsWindow = NSColor(srgbRed: 0.118, green: 0.118, blue: 0.118, alpha: 1)
    /// A step up: the sidebar and the editor's panel.
    static let raised = Color(.sRGB, white: 0.157)
}

/// What's round the photo in the viewer and the editor (Settings › General): a neutral grey, so
/// it never takes the wallpaper's tint as the window's own background does, and how much of it.
enum PhotoSurround {
    static let backdropKey = "photoBackdrop", marginKey = "photoMargin"
    /// Each side's margin, points: the least is the editor's handles' room.
    static let defaultMargin = 12.0
    static let marginRange = 12.0...160.0

    enum Backdrop: String, CaseIterable, Identifiable {
        case light, medium, dark
        var id: Self { self }
        var title: String { rawValue.capitalized }
        /// sRGB greys, equal channels. Medium is middle grey (18 % reflectance); Dark about the
        /// window's charcoal it replaces.
        var color: Color {
            switch self {
            case .light: return Color(.sRGB, white: 0.72)
            case .medium: return Color(.sRGB, white: 0.46)
            case .dark: return Color(.sRGB, white: 0.13)
            }
        }
    }
}

/// The photo's surround in a right-click menu on the canvas: the same settings as Settings ›
/// General, the margin's at a few steps (a value set between them there shows none ticked).
struct SurroundMenu: View {
    @AppStorage(PhotoSurround.backdropKey) private var backdrop = PhotoSurround.Backdrop.dark
    @AppStorage(PhotoSurround.marginKey) private var margin = PhotoSurround.defaultMargin
    static let margins: [(String, Double)] = [("Small", 12), ("Medium", 40), ("Large", 80), ("Extra Large", 160)]

    var body: some View {
        Picker("Background", selection: $backdrop) {
            ForEach(PhotoSurround.Backdrop.allCases) { Text($0.title).tag($0) }
        }
        Picker("Margin", selection: $margin) {
            ForEach(Self.margins, id: \.1) { Text($0.0).tag($0.1) }
        }
    }
}
