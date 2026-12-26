import CoreImage
import Foundation
import Synchronization

/// Drawing a big picture into memory in horizontal bands when the app is short of memory
/// (export only, `bandsWhenShort`). Core Image's own memory for a render grows with the area it
/// draws at once (about 20–30 bytes a pixel over what the picture holds, measured on a full-size
/// export with masks, docs/MASKS-PLAN.md), so a full-size export of a large frame could end the
/// app on the phone. In bands it needs that for one band at a time. Same pixels: Core Image works
/// out what each band reads (its blurs reach past the band), and our kernels read only their own
/// pixel. Slower (each band works out the wide blurs again; about 50 % on a Mac for the editor's
/// renders, Dec 14), so only when the whole wouldn't fit comfortably.
extension EditRenderer {
    /// Whether `draw` may split into bands when memory is short. Set by an export
    /// (`LibraryExportRender.write`) only: the editor's renders keep their time.
    @TaskLocal static var bandsWhenShort = false
    /// Tests: this many bands for every draw, whatever the memory.
    @TaskLocal static var forcedBands: Int?

    /// The memory left a draw wants per pixel to go whole: Core Image's working memory (a
    /// generous 32 bytes) with as much again to spare.
    static let drawBytesPerPixel = 64.0
    /// No band shorter than this; no more bands than `maxBands`.
    static let minBandRows = 256
    static let maxBands = 16

    /// Draws split into bands since launch (for the export's memory line in the log).
    public static let bandedDraws = Atomic<Int>(0)

    /// How many bands to draw `bounds` in: 1 unless `bandsWhenShort` and the app has too little
    /// memory left for Core Image to draw it whole (iOS only: elsewhere none is reported).
    static func bandCount(for bounds: CGRect) -> Int {
        if let forcedBands { return max(1, min(forcedBands, Int(bounds.height))) }
        guard bandsWhenShort, !bounds.isInfinite, !bounds.isEmpty,
              let available = MemoryMeter.available(), available > 0 else { return 1 }
        let need = Double(bounds.width * bounds.height) * drawBytesPerPixel
        guard need > Double(available) else { return 1 }
        let most = max(1, min(maxBands, Int(bounds.height) / minBandRows))
        return min(most, Int((need / Double(available)).rounded(.up)))
    }

    /// `context.render(_:toBitmap:rowBytes:bounds:format:colorSpace:)`, in bands when
    /// `bandCount` says so. `bounds` in whole pixels. The bitmap's first row is the picture's top
    /// (as `cgImage(_:rect:)` relies on).
    static func draw(_ image: CIImage, toBitmap base: UnsafeMutableRawPointer, rowBytes: Int, bounds: CGRect,
                     format: CIFormat, colorSpace: CGColorSpace?, context: CIContext = context) {
        let bands = bandCount(for: bounds)
        guard bands > 1 else {
            context.render(image, toBitmap: base, rowBytes: rowBytes, bounds: bounds, format: format, colorSpace: colorSpace)
            return
        }
        bandedDraws.add(1, ordering: .relaxed)
        let height = Int(bounds.height)
        let rowsPerBand = (height + bands - 1) / bands
        for top in stride(from: 0, to: height, by: rowsPerBand) {
            let rows = min(rowsPerBand, height - top)
            // `top` rows down from the top; Core Image's y runs up.
            let band = CGRect(x: bounds.minX, y: bounds.maxY - CGFloat(top + rows), width: bounds.width, height: CGFloat(rows))
            autoreleasepool {
                context.render(image, toBitmap: base + top * rowBytes, rowBytes: rowBytes, bounds: band,
                               format: format, colorSpace: colorSpace)
            }
        }
    }
}
