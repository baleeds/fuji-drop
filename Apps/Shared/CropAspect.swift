import CoreGraphics
import Foundation

/// The crop tool's aspects (the iPhone's and the Mac's editors).
enum CropAspect: String, CaseIterable, Identifiable {
    case free, original, square, fourFive, threeTwo, sixteenNine
    var id: String { rawValue }
    var label: String {
        switch self {
        case .free: return "Free"
        case .original: return "Original"
        case .square: return "1:1"
        case .fourFive: return "4:5"
        case .threeTwo: return "3:2"
        case .sixteenNine: return "16:9"
        }
    }
    /// Long side / short side; nil for free and original.
    var ratio: Double? {
        switch self {
        case .free, .original: return nil
        case .square: return 1
        case .fourFive: return 5.0 / 4
        case .threeTwo: return 1.5
        case .sixteenNine: return 16.0 / 9
        }
    }
}

import LightsmithKit

extension CropAspect {
    /// Pixel width / height of the picture as it shows (`imageSize`), nil for free. Fixed
    /// aspects run portrait (taller than wide) when `portrait`.
    func pixelRatio(imageSize: CGSize, portrait: Bool) -> Double? {
        if self == .original { return Double(imageSize.width / imageSize.height) }
        guard let r = ratio else { return nil }
        return portrait ? 1 / r : r
    }

    /// Normalized width / height the crop frame keeps while dragging, nil for free.
    func frameAspect(imageSize: CGSize, portrait: Bool) -> Double? {
        guard imageSize.height > 0, let r = pixelRatio(imageSize: imageSize, portrait: portrait) else { return nil }
        return r * Double(imageSize.height / imageSize.width)
    }

    /// The largest crop of this aspect, centred in the picture; nil for free.
    func centredCrop(imageSize: CGSize, portrait: Bool) -> EditSettings.Crop? {
        guard let n = frameAspect(imageSize: imageSize, portrait: portrait) else { return nil }
        let (w, h) = n >= 1 ? (1.0, 1 / n) : (n, 1.0)
        return EditSettings.Crop(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    /// The aspect a crop was made at (within rounding) and whether it runs portrait: Original
    /// for no crop, free if none fits. Portrait otherwise follows the picture's shape.
    static func matching(_ crop: EditSettings.Crop, imageSize: CGSize) -> (aspect: CropAspect, portrait: Bool) {
        let tall = imageSize.height > imageSize.width
        guard imageSize.width > 0, imageSize.height > 0, crop.width > 0, crop.height > 0 else { return (.original, tall) }
        let ratio = crop.width * imageSize.width / (crop.height * imageSize.height)
        func near(_ a: Double, _ b: Double) -> Bool { abs(a / b - 1) < 0.01 }
        if near(ratio, imageSize.width / imageSize.height) { return (.original, tall) }
        for a in CropAspect.allCases {
            guard let r = a.ratio else { continue }
            if near(ratio, r) { return (a, false) }
            if near(ratio, 1 / r) { return (a, true) }
        }
        return (.free, tall)
    }
}
